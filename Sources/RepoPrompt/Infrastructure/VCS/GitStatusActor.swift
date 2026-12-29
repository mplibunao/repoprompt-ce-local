import Foundation

/// Background actor that handles all VCS (git/jj) operations off the main thread.
/// Communicates with `GitViewModel` via `AsyncStream<GitStatusSnapshot>`.
actor GitStatusActor {
    // MARK: - Types

    enum Trigger {
        case initial
        case rootChanged
        case modeChanged
        case popoverOpen
        case explicitRefresh
        case backgroundPoll
        case branchChanged
    }

    struct RepoDetection {
        let rootPath: String
        let isGitRepo: Bool // Kept for compatibility; true for any VCS (git or jj)
        let backendKind: VCSBackendKind?
        let gitWorktreeContext: GitWorktreeContextSummary?
        let contextReadNumber: Int // Of the read that gave gitWorktreeContext
    }

    struct GitStatusSnapshot {
        let rootPath: String
        let gitRootPath: String? // VCS root path (git or jj)
        let isGitRepo: Bool // Kept for compatibility; true for any VCS
        let backendKind: VCSBackendKind?

        let unstagedFiles: [VCSUncommittedFile]
        let currentBranch: String?
        let availableBranches: [VCSBranch]
        let availableRemoteBranches: [VCSBranch]
        let availableTags: [VCSTag]
        let gitWorktreeContext: GitWorktreeContextSummary?
        let contextReadNumber: Int // Of the read that gave gitWorktreeContext

        let totalAdditions: Int
        let totalDeletions: Int
        let commitDelta: (ahead: Int, behind: Int)?
        let errorMessage: String?

        let trigger: Trigger
        let generation: Int
    }

    // MARK: - Private State

    private let vcsService: VCSService
    private let diffEngine: GitDiffEngine

    /// All known workspace roots (from WorkspaceFilesViewModel)
    private var workspaceRoots: [String] = []

    /// Info about each root's VCS status
    private struct RootInfo {
        let isRepo: Bool
        let repoRootPath: String?
        let backendKind: VCSBackendKind?
        let resolvedRepo: VCSResolvedRepo?
        var gitWorktreeContext: GitWorktreeContextSummary?
        var contextReadNumber = 0
    }

    private struct RootContextRequest {
        let rootPath: String
        let resolved: VCSResolvedRepo
    }

    private struct RootContextResult {
        let rootPath: String
        let context: GitWorktreeContextSummary?
    }

    /// rootPath -> repo info
    private var rootInfos: [String: RootInfo] = [:]

    /// The number of the last read of worktree contexts. A read takes the next number when it starts.
    private var lastContextReadNumber = 0

    private var selectedRootPath: String?
    private var selectedDiffBranch: String = "HEAD"
    private var inclusionMode: GitDiffInclusionMode = .none

    private var snapshotGeneration: Int = 0
    private var latestSnapshot: GitStatusSnapshot?

    private var pollingTask: Task<Void, Never>?

    /// Timestamp of last fetch to throttle network calls
    private var lastFetchTime: Date?
    private let fetchThrottleInterval: TimeInterval = 30 // seconds

    /// AsyncStream for consumers
    private var statusContinuation: AsyncStream<GitStatusSnapshot>.Continuation?

    // MARK: - Public Stream

    nonisolated var statusStream: AsyncStream<GitStatusSnapshot> {
        AsyncStream { continuation in
            Task {
                await self.setStatusContinuation(continuation)
            }
        }
    }

    private func setStatusContinuation(_ continuation: AsyncStream<GitStatusSnapshot>.Continuation) {
        statusContinuation = continuation
        if let snap = latestSnapshot {
            continuation.yield(snap)
        }
    }

    // MARK: - Init

    init(vcsService: VCSService = .shared, diffEngine: GitDiffEngine = .shared) {
        self.vcsService = vcsService
        self.diffEngine = diffEngine
    }

    deinit {
        pollingTask?.cancel()
    }

    // MARK: - Root Management

    /// Update the list of workspace roots and return detection results
    func updateRoots(_ roots: [String]) async -> [RepoDetection] {
        let previousRoots = Set(workspaceRoots)
        let currentRoots = Set(roots)
        let removedRoots = previousRoots.subtracting(currentRoots)
        workspaceRoots = roots

        rootInfos = rootInfos.filter { key, _ in currentRoots.contains(key) }

        for root in removedRoots {
            await vcsService.invalidateCache(for: URL(fileURLWithPath: root))
        }

        let rootsToDetect = roots.filter { rootInfos[$0] == nil }
        await withTaskGroup(of: (String, RootInfo).self) { group in
            for root in rootsToDetect {
                group.addTask { [vcsService] in
                    let url = URL(fileURLWithPath: root)
                    if let resolved = await vcsService.resolveRepo(from: url) {
                        return (root, RootInfo(
                            isRepo: true,
                            repoRootPath: resolved.rootURL.path,
                            backendKind: resolved.backendKind,
                            resolvedRepo: resolved,
                            gitWorktreeContext: nil
                        ))
                    } else {
                        return (root, RootInfo(
                            isRepo: false,
                            repoRootPath: nil,
                            backendKind: nil,
                            resolvedRepo: nil,
                            gitWorktreeContext: nil
                        ))
                    }
                }
            }

            for await (root, detected) in group {
                // An overlapping update can have stored a context for this folder already.
                var info = detected
                info.gitWorktreeContext = rootInfos[root]?.gitWorktreeContext
                info.contextReadNumber = rootInfos[root]?.contextReadNumber ?? 0
                rootInfos[root] = info
            }
        }

        await refreshGitWorktreeContexts(for: roots)

        return roots.map { root in
            let info = rootInfos[root]
            return RepoDetection(
                rootPath: root,
                isGitRepo: info?.isRepo ?? false,
                backendKind: info?.backendKind,
                gitWorktreeContext: info?.gitWorktreeContext,
                contextReadNumber: info?.contextReadNumber ?? 0
            )
        }
    }

    private func startContextRead() -> Int {
        lastContextReadNumber += 1
        return lastContextReadNumber
    }

    /// Stores what a read found, unless a read that started later is already stored.
    /// A cancelled read isn't stored because its context can lack the branch.
    private func storeGitWorktreeContext(
        _ context: GitWorktreeContextSummary?,
        readNumber: Int,
        forRootPath rootPath: String
    ) {
        guard !Task.isCancelled, var info = rootInfos[rootPath], info.contextReadNumber < readNumber else { return }
        info.gitWorktreeContext = context
        info.contextReadNumber = readNumber
        rootInfos[rootPath] = info
    }

    private func refreshGitWorktreeContexts(for roots: [String]) async {
        let readNumber = startContextRead()
        let requests = roots.compactMap { root -> RootContextRequest? in
            guard let info = rootInfos[root],
                  info.backendKind == .git,
                  let resolved = info.resolvedRepo
            else { return nil }
            return RootContextRequest(rootPath: root, resolved: resolved)
        }
        guard !requests.isEmpty else { return }

        let checkouts = Dictionary(grouping: requests) { request in
            StandardizedPath.absolute(request.resolved.rootURL.path)
        }
        // The layout comes from disk because a cached one can describe a folder that was deleted or replaced.
        // A checkout without a layout on disk gets a group of its own.
        let repositories = Dictionary(grouping: checkouts.sorted { $0.key < $1.key }) { checkoutPath, _ in
            let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: URL(fileURLWithPath: checkoutPath))
            return layout.map { StandardizedPath.absolute($0.commonDir.path) } ?? checkoutPath
        }

        await withTaskGroup(of: [RootContextResult].self) { group in
            for (commonGitDir, checkouts) in repositories {
                group.addTask { [vcsService] in
                    var results: [RootContextResult] = []
                    var shared: [GitWorktreeDescriptor] = []
                    for (checkoutPath, requests) in checkouts {
                        guard let resolved = requests.first?.resolved else { continue }
                        // Without a record at exactly its root, a checkout lists for itself.
                        let worktrees: [GitWorktreeDescriptor]?
                        if let exact = shared.first(where: { StandardizedPath.absolute($0.path) == checkoutPath }) {
                            worktrees = [exact]
                            await vcsService.gitBackend().cacheLayout(ofCheckoutAt: resolved.rootURL)
                        } else {
                            worktrees = try? await vcsService.listGitWorktrees(for: resolved)
                            // Only records of this repository are shared.
                            shared += (worktrees ?? []).filter {
                                StandardizedPath.absolute($0.repository.commonGitDir) == commonGitDir
                            }
                        }
                        for request in requests {
                            let context = await vcsService.gitWorktreeContext(
                                for: URL(fileURLWithPath: request.rootPath),
                                resolved: request.resolved,
                                worktrees: worktrees
                            )
                            results.append(RootContextResult(rootPath: request.rootPath, context: context))
                        }
                    }
                    return results
                }
            }

            for await results in group {
                for result in results {
                    storeGitWorktreeContext(result.context, readNumber: readNumber, forRootPath: result.rootPath)
                }
            }
        }
    }

    func gitEnabledRootPaths() -> [String] {
        workspaceRoots.filter { rootInfos[$0]?.isRepo ?? false }
    }

    func setSelectedRoot(_ rootPath: String?) async {
        guard selectedRootPath != rootPath else { return }
        selectedRootPath = rootPath
        await refresh(trigger: .rootChanged)
    }

    // MARK: - Mode & Branch Management

    func setInclusionMode(_ mode: GitDiffInclusionMode) async {
        guard inclusionMode != mode else { return }
        inclusionMode = mode

        if mode == .none {
            stopPolling()
        } else {
            startPollingIfNeeded()
            await refresh(trigger: .modeChanged)
        }
    }

    func setSelectedDiffBranch(_ branch: String) async {
        guard selectedDiffBranch != branch else { return }
        selectedDiffBranch = branch
        await refresh(trigger: .branchChanged)
    }

    func getSelectedDiffBranch() -> String {
        selectedDiffBranch
    }

    func loadGitBranchSwitchOptions(forRootPath rootPath: String) async throws -> GitBranchSwitchOptions {
        try await vcsService.gitBranchSwitchOptions(at: URL(fileURLWithPath: rootPath))
    }

    func preflightGitBranchSwitch(
        branchName: String,
        forRootPath rootPath: String
    ) async throws -> GitBranchSwitchPreflight {
        try await vcsService.preflightGitBranchSwitch(
            branchName: branchName,
            at: URL(fileURLWithPath: rootPath)
        )
    }

    func switchGitBranch(
        _ request: GitBranchSwitchRequest,
        forRootPath rootPath: String
    ) async throws -> (result: GitBranchSwitchResult, context: GitWorktreeContextSummary?, contextReadNumber: Int) {
        let rootURL = URL(fileURLWithPath: rootPath)
        let result = try await vcsService.switchGitBranch(request, at: rootURL)
        let readNumber = startContextRead()
        let context = await vcsService.gitWorktreeContext(for: rootURL)
        for key in rootInfoKeys(matching: rootPath, context: context) {
            storeGitWorktreeContext(context, readNumber: readNumber, forRootPath: key)
        }
        if selectedRootMatches(rootPath, context: context) {
            await refresh(trigger: .branchChanged)
        }
        return (result, context, readNumber)
    }

    private func rootInfoKeys(matching rootPath: String, context: GitWorktreeContextSummary?) -> [String] {
        let targetIdentities = checkoutIdentities(rootPath: rootPath, context: context)
        var matches: [String] = []
        var seen = Set<String>()

        for (key, info) in rootInfos {
            guard rootInfoMatches(key: key, info: info, targetIdentities: targetIdentities) else { continue }
            if seen.insert(key).inserted {
                matches.append(key)
            }
        }
        return matches.isEmpty ? [rootPath] : matches
    }

    private func checkoutIdentities(
        rootPath: String,
        context: GitWorktreeContextSummary?
    ) -> Set<CheckoutPathIdentity> {
        Set([rootPath, context?.worktreePath].compactMap(CheckoutPathIdentity.init))
    }

    private func rootInfoCheckoutIdentities(key: String, info: RootInfo) -> Set<CheckoutPathIdentity> {
        Set([
            key,
            info.gitWorktreeContext?.worktreePath,
            info.repoRootPath,
            info.resolvedRepo?.rootURL.path
        ].compactMap(CheckoutPathIdentity.init))
    }

    private func rootInfoMatches(
        key: String,
        info: RootInfo,
        targetIdentities: Set<CheckoutPathIdentity>
    ) -> Bool {
        !rootInfoCheckoutIdentities(key: key, info: info).isDisjoint(with: targetIdentities)
    }

    private func selectedRootMatches(_ rootPath: String, context: GitWorktreeContextSummary?) -> Bool {
        guard let selectedRootPath,
              let selectedInfo = rootInfo(for: selectedRootPath),
              !checkoutIdentities(rootPath: rootPath, context: context).isEmpty
        else { return false }
        return rootInfoMatches(
            key: selectedInfo.key,
            info: selectedInfo.info,
            targetIdentities: checkoutIdentities(rootPath: rootPath, context: context)
        )
    }

    private func rootInfo(for rootPath: String) -> (key: String, info: RootInfo)? {
        if let info = rootInfos[rootPath] {
            return (rootPath, info)
        }
        guard let identity = CheckoutPathIdentity(rootPath) else { return nil }
        return rootInfos.first { key, info in
            rootInfoCheckoutIdentities(key: key, info: info).contains(identity)
        }.map { (key: $0.key, info: $0.value) }
    }

    // MARK: - Fetch Management

    /// Fetch from remotes if enough time has passed since last fetch
    /// Returns true if fetch was performed, false if throttled
    @discardableResult
    private func fetchIfNeeded(at repoURL: URL) async -> Bool {
        // Check if we should throttle
        if let lastFetch = lastFetchTime,
           Date().timeIntervalSince(lastFetch) < fetchThrottleInterval
        {
            return false
        }

        // Perform fetch
        do {
            try await vcsService.fetch(at: repoURL)
            lastFetchTime = Date()
            return true
        } catch {
            // Fetch failed (maybe no network), but don't block the rest of the operation
            // Just update timestamp to avoid retrying too frequently
            lastFetchTime = Date()
            return false
        }
    }

    /// Check if a branch name looks like a remote branch (contains "/")
    private func isRemoteBranch(_ branchName: String) -> Bool {
        branchName.contains("/") && branchName != "HEAD"
    }

    // MARK: - Status Refresh

    @discardableResult
    func refresh(trigger: Trigger) async -> GitStatusSnapshot? {
        guard let rootPath = selectedRootPath else {
            snapshotGeneration &+= 1
            let snap = GitStatusSnapshot(
                rootPath: "",
                gitRootPath: nil,
                isGitRepo: false,
                backendKind: nil,
                unstagedFiles: [],
                currentBranch: nil,
                availableBranches: [],
                availableRemoteBranches: [],
                availableTags: [],
                gitWorktreeContext: nil,
                contextReadNumber: 0,
                totalAdditions: 0,
                totalDeletions: 0,
                commitDelta: nil,
                errorMessage: "No root folder selected",
                trigger: trigger,
                generation: snapshotGeneration
            )
            latestSnapshot = snap
            statusContinuation?.yield(snap)
            return snap
        }

        // For background polls, skip work if git is disabled
        if inclusionMode == .none && trigger == .backgroundPoll {
            return latestSnapshot
        }

        let rootInfo = rootInfos[rootPath]
        let isRepo = rootInfo?.isRepo ?? false
        let gitRootPath = rootInfo?.repoRootPath
        let backendKind = rootInfo?.backendKind

        // If not a repo, emit an error snapshot.
        // A folder that is no longer a checkout is skipped, and a request for it is refused.
        guard isRepo, let gitRoot = gitRootPath, let resolvedRepo = rootInfo?.resolvedRepo, resolvedRepo.isCheckout else {
            storeGitWorktreeContext(nil, readNumber: startContextRead(), forRootPath: rootPath)
            snapshotGeneration &+= 1
            let snap = GitStatusSnapshot(
                rootPath: rootPath,
                gitRootPath: nil,
                isGitRepo: false,
                backendKind: nil,
                unstagedFiles: [],
                currentBranch: nil,
                availableBranches: [],
                availableRemoteBranches: [],
                availableTags: [],
                gitWorktreeContext: rootInfos[rootPath]?.gitWorktreeContext,
                contextReadNumber: rootInfos[rootPath]?.contextReadNumber ?? 0,
                totalAdditions: 0,
                totalDeletions: 0,
                commitDelta: nil,
                errorMessage: "Not a VCS repository",
                trigger: trigger,
                generation: snapshotGeneration
            )
            latestSnapshot = snap
            statusContinuation?.yield(snap)
            return snap
        }

        let repoURL = URL(fileURLWithPath: gitRoot)
        let backend = await vcsService.backend(forRepoRoot: repoURL)

        // Auto-fetch from remotes when popover opens to get latest remote branch refs
        if trigger == .popoverOpen {
            await fetchIfNeeded(at: repoURL)
        }

        // Compute compare spec (normalize HEAD for jj backend)
        let baseRef = backend.normalizeBaseRef(selectedDiffBranch)
        let compareSpec: GitDiffCompareSpec = selectedDiffBranch.caseInsensitiveCompare("HEAD") == .orderedSame
            ? .uncommitted(base: baseRef)
            : .uncommittedMergeBase(base: baseRef)

        // Parallel fetch from VCS backend
        async let statsTask: (files: [VCSUncommittedFile], error: Error?) = {
            do {
                let files = try await backend.getChangedFilesStats(
                    compare: compareSpec,
                    includeUntrackedWhenApplicable: true,
                    detectRenames: false,
                    at: repoURL
                )
                return (files, nil)
            } catch {
                return ([], error)
            }
        }()
        async let branchTask = (try? backend.getCurrentBranch(at: repoURL))
        async let branchesTask = (try? backend.getLocalBranches(at: repoURL, limit: 50))
        async let remoteBranchesTask = (try? backend.getRemoteBranches(at: repoURL, limit: 10))
        async let tagsTask = (try? backend.getTags(at: repoURL, limit: 50))
        let readNumber = startContextRead()
        // The poll doesn't list worktrees. It publishes the summary that the last read stored.
        async let gitWorktreeContextTask = trigger == .backgroundPoll
            ? nil
            : vcsService.gitWorktreeContext(for: URL(fileURLWithPath: rootPath), resolved: resolvedRepo)

        var files: [VCSUncommittedFile] = []
        var currentBranch: String?
        var branches: [VCSBranch] = []
        var remoteBranches: [VCSBranch] = []
        var tags: [VCSTag] = []
        var errorMsg: String?
        var delta: (ahead: Int, behind: Int)?

        let statsResult = await statsTask
        files = statsResult.files
        if let error = statsResult.error {
            errorMsg = error.localizedDescription
        }
        currentBranch = await branchTask
        branches = await branchesTask ?? []
        remoteBranches = await remoteBranchesTask ?? []
        tags = await tagsTask ?? []
        if trigger != .backgroundPoll {
            await storeGitWorktreeContext(gitWorktreeContextTask, readNumber: readNumber, forRootPath: rootPath)
        }

        // Ahead/behind for non-tag branches (only when comparing to a branch, not HEAD)
        if selectedDiffBranch != "HEAD" {
            let isTag = tags.contains { $0.name == selectedDiffBranch }
            if !isTag {
                delta = try? await backend.getAheadBehind(vs: selectedDiffBranch, at: repoURL)
            }
        }

        let totalAdd = files.compactMap(\.additions).reduce(0, +)
        let totalDel = files.compactMap(\.deletions).reduce(0, +)

        let sortedBranches = branches.sortedForDisplay(by: .recent)
        var cappedBranches = Array(sortedBranches.prefix(10))
        if selectedDiffBranch != "HEAD",
           !cappedBranches.contains(where: { $0.name == selectedDiffBranch }),
           let selectedBranch = branches.first(where: { $0.name == selectedDiffBranch })
        {
            cappedBranches.insert(selectedBranch, at: 0)
            if cappedBranches.count > 10 {
                cappedBranches.removeLast()
            }
        }

        // Remote branches are already sorted by most recent commit date from GitService
        // Cap to 10 but keep selected remote branch visible if it's a remote ref
        var cappedRemoteBranches = Array(remoteBranches.prefix(10))
        if selectedDiffBranch != "HEAD",
           selectedDiffBranch.contains("/"), // Remote branches contain "/" (e.g., origin/main)
           !cappedRemoteBranches.contains(where: { $0.name == selectedDiffBranch }),
           let selectedRemote = remoteBranches.first(where: { $0.name == selectedDiffBranch })
        {
            cappedRemoteBranches.insert(selectedRemote, at: 0)
            if cappedRemoteBranches.count > 10 {
                cappedRemoteBranches.removeLast()
            }
        }

        // Read after the last suspension, so a branch switch during this refresh isn't undone.
        let storedInfo = rootInfos[rootPath]
        snapshotGeneration &+= 1
        let snap = GitStatusSnapshot(
            rootPath: rootPath,
            gitRootPath: gitRoot,
            isGitRepo: true,
            backendKind: backendKind,
            unstagedFiles: files,
            currentBranch: currentBranch,
            availableBranches: cappedBranches,
            availableRemoteBranches: cappedRemoteBranches,
            availableTags: tags,
            gitWorktreeContext: storedInfo?.gitWorktreeContext,
            contextReadNumber: storedInfo?.contextReadNumber ?? 0,
            totalAdditions: totalAdd,
            totalDeletions: totalDel,
            commitDelta: delta,
            errorMessage: errorMsg,
            trigger: trigger,
            generation: snapshotGeneration
        )

        latestSnapshot = snap
        statusContinuation?.yield(snap)
        return snap
    }

    // MARK: - Polling

    private func startPollingIfNeeded() {
        guard pollingTask == nil, inclusionMode != .none else { return }

        pollingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled {
                    break
                }

                guard inclusionMode != .none else { break }
                _ = await refresh(trigger: .backgroundPoll)
            }
        }
    }

    private func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    func restartPollingIfNeeded() {
        stopPolling()
        startPollingIfNeeded()
    }

    // MARK: - Diff Generation

    private func ensureSnapshot(for rootPath: String, forceRefresh: Bool = false) async -> GitStatusSnapshot? {
        if !forceRefresh, let snap = latestSnapshot, snap.rootPath == rootPath {
            return snap
        }
        return await refresh(trigger: .explicitRefresh)
    }

    func generateDiff(
        rootPath: String,
        inclusionMode: GitDiffInclusionMode,
        selectedAbsolutePaths: [String],
        vsBranch explicitBranch: String? = nil,
        forceRefreshSnapshot: Bool = false
    ) async -> String? {
        // A folder that is no longer a checkout is skipped, and a request for it is refused.
        guard inclusionMode != .none,
              let snap = await ensureSnapshot(for: rootPath, forceRefresh: forceRefreshSnapshot),
              snap.rootPath == rootPath,
              snap.isGitRepo,
              let gitRoot = snap.gitRootPath,
              rootInfos[rootPath]?.resolvedRepo?.isCheckout == true
        else { return nil }

        let repoURL = URL(fileURLWithPath: gitRoot)
        let effectiveBranch = explicitBranch ?? selectedDiffBranch

        // Auto-fetch when comparing against a remote branch to ensure we have latest refs
        if isRemoteBranch(effectiveBranch) {
            await fetchIfNeeded(at: repoURL)
        }

        let scope: GitDiffScope = (inclusionMode == .all) ? .all : .selected
        let selectedAbs = (inclusionMode == .selectedFiles) ? selectedAbsolutePaths : []
        do {
            let target: GitDiffTarget = effectiveBranch.caseInsensitiveCompare("HEAD") == .orderedSame
                ? .uncommitted(base: effectiveBranch)
                : .uncommittedMergeBase(base: effectiveBranch)
            let result = try await diffEngine.diffText(
                target: target,
                scope: scope,
                selectedAbsolutePaths: selectedAbs,
                repoURL: repoURL,
                useCache: !forceRefreshSnapshot
            )
            return result.text.isEmpty ? nil : result.text
        } catch {
            return nil
        }
    }

    /// Get the latest snapshot synchronously (useful for checking current state)
    func getLatestSnapshot() -> GitStatusSnapshot? {
        latestSnapshot
    }
}
