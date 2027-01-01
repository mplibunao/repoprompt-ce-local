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
        let contextReadNumber: Int // Of the read or checkout change that last set gitWorktreeContext
        let checkNumber: Int // Of the check that gave isGitRepo
        let checkoutChangeNumber: Int // Reads of an earlier checkout in this folder have a lower number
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
        let contextReadNumber: Int // Of the read or checkout change that last set gitWorktreeContext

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

    /// The number of the check that last changed `workspaceRoots`
    private var rootListNumber = 0

    /// The checkout at a resolved root. Another repository at the same path is another checkout.
    private struct Checkout: Equatable {
        let rootPath: String
        let repositoryKey: GitWorkspaceAuthorityRepositoryKey? // Nil for Jujutsu

        /// Reads the disk. Nil if the root holds no checkout now.
        init?(at resolved: VCSResolvedRepo) {
            rootPath = resolved.rootURL.path
            guard resolved.backendKind == .git else {
                repositoryKey = nil
                return
            }
            guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: resolved.rootURL) else { return nil }
            repositoryKey = GitWorkspaceAuthorityRepositoryKey(layout: layout)
        }
    }

    /// Info about each root's VCS status
    private struct RootInfo {
        /// Stays while the checkout is missing, so that a repository in a parent folder can't take over the folder.
        var resolvedRepo: VCSResolvedRepo?
        private(set) var checkout: Checkout?
        private(set) var checkoutChangeNumber = 0
        private(set) var gitWorktreeContext: GitWorktreeContextSummary?
        private(set) var contextReadNumber = 0

        var isRepo: Bool {
            checkout != nil
        }

        /// The context and every later read have at least `number`, and reads of the earlier checkout have a lower one.
        mutating func changeCheckout(to newCheckout: Checkout?, context: GitWorktreeContextSummary?, number: Int) {
            checkout = newCheckout
            checkoutChangeNumber = number
            gitWorktreeContext = context
            contextReadNumber = number
        }

        /// Keeps the context of a read that started later. A folder without a checkout gets no context.
        mutating func acceptContext(_ context: GitWorktreeContextSummary?, readNumber: Int) {
            guard contextReadNumber < readNumber, isRepo || context == nil else { return }
            gitWorktreeContext = context
            contextReadNumber = readNumber
        }
    }

    private struct RootContextRequest {
        let rootPath: String
        let resolved: VCSResolvedRepo
        let checkout: Checkout
    }

    private struct RootContextResult {
        let checkout: Checkout
        let context: GitWorktreeContextSummary?
    }

    /// rootPath -> repo info
    private var rootInfos: [String: RootInfo] = [:]

    /// Numbers folder checks, checkout changes, and reads of a worktree context or a status.
    /// They share one sequence so that a checkout change outranks every read that started before it.
    private var lastSequenceNumber = 0
    private var lastAcceptedCheckNumber = 0

    private var selectedRootPath: String?
    private var lastSelectionChangeNumber = 0 // Issued by the model, not part of the sequence above
    private var selectedDiffBranch: String = "HEAD"
    private var inclusionMode: GitDiffInclusionMode = .none

    private var snapshotGeneration: Int = 0
    /// The read and the checkout that the last published status of a root is of. The checkout is nil if the root had none.
    private var publishedStatus: (readNumber: Int, rootPath: String, checkout: Checkout?)?
    private var latestSnapshot: GitStatusSnapshot?
    private var activeRefreshes = 0
    private var refreshDrainWaiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG
        private var test_refreshDrainStarted: (@Sendable () -> Void)?
    #endif

    private var pollingTask: Task<Void, Never>?
    private var waitForNextPoll: @Sendable () async throws -> Void = {
        try await Task.sleep(nanoseconds: 5_000_000_000)
    }

    /// Set for good when the window closes.
    private var isShutDown = false

    /// Work that a closed window left running ends like cancelled work, without storing or publishing its result.
    private var isStopped: Bool {
        isShutDown || Task.isCancelled
    }

    /// Timestamp of last fetch to throttle network calls
    private var lastFetchTime: Date?
    private let fetchThrottleInterval: TimeInterval = 30 // seconds
    private var activeFetches: Set<Task<Void, any Error>> = []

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
        guard !isShutDown else {
            continuation.finish()
            return
        }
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

    /// Checks every workspace root and returns what it found, in workspace order.
    /// The result is empty if the check was cancelled, overtaken by a newer check or another list of roots, or ended
    /// by the close of the window.
    func updateRoots(_ roots: [String]) async -> [RepoDetection] {
        guard !isStopped else { return [] }
        let checkNumber = nextSequenceNumber()
        let removedRoots = Set(workspaceRoots).subtracting(roots)
        if workspaceRoots != roots {
            workspaceRoots = roots
            rootListNumber = checkNumber
            rootInfos = rootInfos.filter { key, _ in roots.contains(key) }
        }
        let listNumber = rootListNumber
        func isCurrent() -> Bool {
            !isStopped && rootListNumber == listNumber && lastAcceptedCheckNumber <= checkNumber
        }

        for root in removedRoots {
            await vcsService.invalidateCache(for: URL(fileURLWithPath: root))
        }
        guard isCurrent() else { return [] }

        let resolutions = await resolveRoots(roots)
        guard isCurrent() else { return [] }

        let contexts = await readGitWorktreeContexts(for: resolutions)
        guard isCurrent() else { return [] }

        if acceptCheck(checkNumber, resolutions: resolutions, contexts: contexts) {
            latestSnapshot = nil
            _ = await refresh(trigger: .rootChanged, listsWorktrees: false)
            guard isCurrent() else { return [] }
        }

        return roots.map { root in
            let info = rootInfos[root]
            let isRepo = info?.isRepo ?? false
            return RepoDetection(
                rootPath: root,
                isGitRepo: isRepo,
                backendKind: isRepo ? info?.resolvedRepo?.backendKind : nil,
                gitWorktreeContext: info?.gitWorktreeContext,
                contextReadNumber: info?.contextReadNumber ?? 0,
                checkNumber: checkNumber,
                checkoutChangeNumber: info?.checkoutChangeNumber ?? 0
            )
        }
    }

    /// The repository of each root that has one. A root keeps the repository it was resolved to.
    private func resolveRoots(_ roots: [String]) async -> [String: VCSResolvedRepo] {
        let found = await withTaskGroup(of: (String, VCSResolvedRepo?).self) { group in
            for root in roots where rootInfos[root]?.resolvedRepo == nil {
                let isFirstCheck = rootInfos[root] == nil
                group.addTask { [vcsService] in
                    await (root, vcsService.resolveRepo(from: URL(fileURLWithPath: root), allowsCommandFallback: isFirstCheck))
                }
            }
            return await group.reduce(into: [String: VCSResolvedRepo]()) { $0[$1.0] = $1.1 }
        }
        return roots.reduce(into: found) { resolutions, root in
            resolutions[root] = rootInfos[root]?.resolvedRepo ?? resolutions[root]
        }
    }

    /// Stores the results of a check all at once. Returns whether the status of the selected root has to be read again.
    private func acceptCheck(
        _ checkNumber: Int,
        resolutions: [String: VCSResolvedRepo],
        contexts: [String: RootContextResult]
    ) -> Bool {
        lastAcceptedCheckNumber = checkNumber
        // Taken now, because reads that started during the check can be of the earlier checkout.
        let changeNumber = nextSequenceNumber()
        var needsStatusRead = false
        for root in workspaceRoots {
            var info = rootInfos[root] ?? RootInfo()
            info.resolvedRepo = info.resolvedRepo ?? resolutions[root]
            // Read again, because the checkout can have changed since its worktrees were listed.
            let checkout = info.resolvedRepo.flatMap(Checkout.init(at:))
            let result = contexts[root]
            let isResultCurrent = result?.checkout == checkout
            if root == selectedRootPath {
                // A status can be of a checkout that no check has seen, or its last read can have been cancelled.
                let isStatusOfAnotherCheckout = publishedStatus?.rootPath == root && publishedStatus?.checkout != checkout
                needsStatusRead = info.checkout != checkout || isStatusOfAnotherCheckout
            }
            if info.checkout != checkout {
                info.changeCheckout(to: checkout, context: isResultCurrent ? result?.context : nil, number: changeNumber)
            } else if isResultCurrent {
                info.acceptContext(result?.context, readNumber: checkNumber)
            }
            rootInfos[root] = info
        }
        return needsStatusRead
    }

    private func nextSequenceNumber() -> Int {
        lastSequenceNumber += 1
        return lastSequenceNumber
    }

    /// Stores what a read found, unless a read that started later is already stored.
    /// A stopped read isn't stored. The context of a cancelled one can lack the branch.
    private func storeGitWorktreeContext(
        _ context: GitWorktreeContextSummary?,
        readNumber: Int,
        forRootPath rootPath: String
    ) {
        guard !isStopped, var info = rootInfos[rootPath] else { return }
        info.acceptContext(context, readNumber: readNumber)
        rootInfos[rootPath] = info
    }

    /// The context of each root that holds a Git checkout now, with the checkout it describes.
    private func readGitWorktreeContexts(
        for resolutions: [String: VCSResolvedRepo]
    ) async -> [String: RootContextResult] {
        let requests = resolutions.compactMap { root, resolved -> RootContextRequest? in
            guard resolved.backendKind == .git, let checkout = Checkout(at: resolved) else { return nil }
            return RootContextRequest(rootPath: root, resolved: resolved, checkout: checkout)
        }
        let checkouts = Dictionary(grouping: requests) { request in
            StandardizedPath.absolute(request.resolved.rootURL.path)
        }
        // Checkouts with the same common Git directory belong to one repository, so one listing can cover them.
        let repositories = Dictionary(grouping: checkouts.sorted { $0.key < $1.key }) { checkoutPath, requests in
            (requests.first?.checkout.repositoryKey?.standardizedCommonDirectoryPath).map(StandardizedPath.absolute)
                ?? checkoutPath
        }

        return await withTaskGroup(of: [String: RootContextResult].self) { group in
            for (commonGitDir, checkouts) in repositories {
                group.addTask { [vcsService] in
                    var results: [String: RootContextResult] = [:]
                    var shared: [GitWorktreeDescriptor] = []
                    for (checkoutPath, requests) in checkouts {
                        guard let resolved = requests.first?.resolved else { continue }
                        // Without a record at exactly its root, a checkout lists for itself.
                        let worktrees: [GitWorktreeDescriptor]?
                        if let exact = shared.first(where: { StandardizedPath.absolute($0.path) == checkoutPath }) {
                            worktrees = [exact]
                            await vcsService.gitBackend().rememberCheckout(at: resolved.rootURL)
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
                            results[request.rootPath] = RootContextResult(checkout: request.checkout, context: context)
                        }
                    }
                    return results
                }
            }
            return await group.reduce(into: [:]) { $0.merge($1) { _, new in new } }
        }
    }

    func gitEnabledRootPaths() -> [String] {
        workspaceRoots.filter { rootInfos[$0]?.isRepo ?? false }
    }

    /// Selections from separate tasks can arrive in another order. With `changeNumber`, an older one is ignored.
    /// A newer one always reads the status, because the model drops a root's snapshots while another is selected.
    func setSelectedRoot(_ rootPath: String?, changeNumber: Int? = nil) async {
        guard !isShutDown else { return }
        if let changeNumber {
            guard lastSelectionChangeNumber < changeNumber else { return }
            lastSelectionChangeNumber = changeNumber
        } else if selectedRootPath == rootPath {
            return
        }
        selectedRootPath = rootPath
        await refresh(trigger: .rootChanged)
    }

    // MARK: - Mode & Branch Management

    func setInclusionMode(_ mode: GitDiffInclusionMode) async {
        guard !isShutDown, inclusionMode != mode else { return }
        inclusionMode = mode

        if mode == .none {
            stopPolling()
        } else {
            startPollingIfNeeded()
            await refresh(trigger: .modeChanged)
        }
    }

    func setSelectedDiffBranch(_ branch: String) async {
        guard !isShutDown, selectedDiffBranch != branch else { return }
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
        let readNumber = nextSequenceNumber()
        // After the close nobody uses the new context, so it isn't read.
        guard !isShutDown else { return (result, nil, readNumber) }
        let context = await vcsService.gitWorktreeContext(for: rootURL)
        for key in rootInfoKeys(matching: rootPath, context: context) {
            storeGitWorktreeContext(context, readNumber: readNumber, forRootPath: key)
        }
        if selectedRootMatches(rootPath, context: context) {
            await refresh(trigger: .branchChanged)
        }
        // A folder that the last check found without a checkout gets its context back with the next check.
        let isOutsidePicker = rootInfos[rootPath]?.isRepo == false
        return (result, isOutsidePicker ? nil : context, readNumber)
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

    /// Fetches from the remotes, unless the work is stopped or a fetch ended less than `fetchThrottleInterval` ago.
    /// A failed or cancelled fetch counts too, so that an unreachable remote isn't asked again at once.
    private func fetchIfNeeded(at repoURL: URL) async {
        guard !isStopped else { return }

        // Check if we should throttle
        if let lastFetch = lastFetchTime,
           Date().timeIntervalSince(lastFetch) < fetchThrottleInterval
        {
            return
        }

        // Perform fetch. It has its own task so that the close of the window can cancel it: a slow network must not
        // hold up the close, which waits for the refresh that asked for the fetch.
        let fetch = Task { [vcsService] in
            try await vcsService.fetch(at: repoURL)
        }
        activeFetches.insert(fetch)
        defer { activeFetches.remove(fetch) }
        try? await withTaskCancellationHandler {
            try await fetch.value
        } onCancel: {
            fetch.cancel()
        }
        lastFetchTime = Date()
    }

    /// Check if a branch name looks like a remote branch (contains "/")
    private func isRemoteBranch(_ branchName: String) -> Bool {
        branchName.contains("/") && branchName != "HEAD"
    }

    // MARK: - Status Refresh

    /// Publishes the status of the selected root. If its checkout is replaced during the read, the new one is read.
    /// Nil if the read was cancelled, the window closed or the root left the workspace. Also nil if a newer read is
    /// already published, or is on its way because another root or comparison was selected.
    @discardableResult
    func refresh(trigger: Trigger) async -> GitStatusSnapshot? {
        // The poll doesn't list worktrees. It publishes the summary that the last read stored.
        await refresh(trigger: trigger, listsWorktrees: trigger != .backgroundPoll)
    }

    private func refresh(trigger: Trigger, listsWorktrees: Bool) async -> GitStatusSnapshot? {
        guard !isStopped else { return nil }
        activeRefreshes += 1
        defer {
            activeRefreshes -= 1
            if activeRefreshes == 0 {
                let waiters = refreshDrainWaiters
                refreshDrainWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        guard let rootPath = selectedRootPath else {
            return publishEmptyStatus(at: nil, trigger: trigger)
        }

        // For background polls, skip work if git is disabled
        if inclusionMode == .none && trigger == .backgroundPoll {
            return latestSnapshot
        }

        // A folder that is no longer a checkout is skipped, and a request for it is refused.
        guard let rootInfo = rootInfos[rootPath], rootInfo.isRepo,
              let resolvedRepo = rootInfo.resolvedRepo, resolvedRepo.isCheckout
        else {
            return publishEmptyStatus(at: rootPath, trigger: trigger)
        }

        let gitRoot = resolvedRepo.rootURL.path
        let diffBranch = selectedDiffBranch
        let repoURL = URL(fileURLWithPath: gitRoot)
        let backend = await vcsService.backend(forRepoRoot: repoURL)

        // Auto-fetch from remotes when popover opens to get latest remote branch refs
        if trigger == .popoverOpen {
            await fetchIfNeeded(at: repoURL)
        }
        guard !isStopped else { return nil }

        // Taken after the fetch, which is long enough for another checkout to take the folder.
        let checkout = Checkout(at: resolvedRepo)

        // Compute compare spec (normalize HEAD for jj backend)
        let baseRef = backend.normalizeBaseRef(diffBranch)
        let compareSpec: GitDiffCompareSpec = diffBranch.caseInsensitiveCompare("HEAD") == .orderedSame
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
        let readNumber = nextSequenceNumber()
        async let gitWorktreeContextTask = listsWorktrees
            ? vcsService.gitWorktreeContext(for: URL(fileURLWithPath: rootPath), resolved: resolvedRepo)
            : nil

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
        if listsWorktrees {
            await storeGitWorktreeContext(gitWorktreeContextTask, readNumber: readNumber, forRootPath: rootPath)
        }
        guard !isStopped else { return nil }

        // Ahead/behind for non-tag branches (only when comparing to a branch, not HEAD)
        if diffBranch != "HEAD" {
            let isTag = tags.contains { $0.name == diffBranch }
            if !isTag {
                delta = try? await backend.getAheadBehind(vs: diffBranch, at: repoURL)
            }
        }

        let totalAdd = files.compactMap(\.additions).reduce(0, +)
        let totalDel = files.compactMap(\.deletions).reduce(0, +)

        let sortedBranches = branches.sortedForDisplay(by: .recent)
        var cappedBranches = Array(sortedBranches.prefix(10))
        if diffBranch != "HEAD",
           !cappedBranches.contains(where: { $0.name == diffBranch }),
           let selectedBranch = branches.first(where: { $0.name == diffBranch })
        {
            cappedBranches.insert(selectedBranch, at: 0)
            if cappedBranches.count > 10 {
                cappedBranches.removeLast()
            }
        }

        // Remote branches are already sorted by most recent commit date from GitService
        // Cap to 10 but keep selected remote branch visible if it's a remote ref
        var cappedRemoteBranches = Array(remoteBranches.prefix(10))
        if diffBranch != "HEAD",
           diffBranch.contains("/"), // Remote branches contain "/" (e.g., origin/main)
           !cappedRemoteBranches.contains(where: { $0.name == diffBranch }),
           let selectedRemote = remoteBranches.first(where: { $0.name == diffBranch })
        {
            cappedRemoteBranches.insert(selectedRemote, at: 0)
            if cappedRemoteBranches.count > 10 {
                cappedRemoteBranches.removeLast()
            }
        }

        // The reads above suspend, so their result counts only if nothing newer came in between.
        guard !isStopped, (publishedStatus?.readNumber ?? 0) < readNumber,
              selectedRootPath == rootPath, selectedDiffBranch == diffBranch,
              let storedInfo = rootInfos[rootPath]
        else { return nil }
        guard let checkout, checkout == Checkout(at: resolvedRepo) else {
            return await refresh(trigger: trigger, listsWorktrees: listsWorktrees)
        }
        publishedStatus = (readNumber, rootPath, checkout)
        return publish { generation in
            GitStatusSnapshot(
                rootPath: rootPath,
                gitRootPath: gitRoot,
                isGitRepo: true,
                backendKind: resolvedRepo.backendKind,
                unstagedFiles: files,
                currentBranch: currentBranch,
                availableBranches: cappedBranches,
                availableRemoteBranches: cappedRemoteBranches,
                availableTags: tags,
                gitWorktreeContext: storedInfo.gitWorktreeContext,
                contextReadNumber: storedInfo.contextReadNumber,
                totalAdditions: totalAdd,
                totalDeletions: totalDel,
                commitDelta: delta,
                errorMessage: errorMsg,
                trigger: trigger,
                generation: generation
            )
        }
    }

    /// For a root without a checkout, or for no selected root if `rootPath` is nil.
    private func publishEmptyStatus(at rootPath: String?, trigger: Trigger) -> GitStatusSnapshot {
        if let rootPath {
            let readNumber = nextSequenceNumber()
            storeGitWorktreeContext(nil, readNumber: readNumber, forRootPath: rootPath)
            publishedStatus = (readNumber, rootPath, nil)
        }
        let info = rootPath.flatMap { rootInfos[$0] }
        return publish { generation in
            GitStatusSnapshot(
                rootPath: rootPath ?? "",
                gitRootPath: nil,
                isGitRepo: false,
                backendKind: nil,
                unstagedFiles: [],
                currentBranch: nil,
                availableBranches: [],
                availableRemoteBranches: [],
                availableTags: [],
                gitWorktreeContext: info?.gitWorktreeContext,
                contextReadNumber: info?.contextReadNumber ?? 0,
                totalAdditions: 0,
                totalDeletions: 0,
                commitDelta: nil,
                errorMessage: rootPath == nil ? "No root folder selected" : "Not a VCS repository",
                trigger: trigger,
                generation: generation
            )
        }
    }

    private func publish(_ makeSnapshot: (_ generation: Int) -> GitStatusSnapshot) -> GitStatusSnapshot {
        snapshotGeneration &+= 1
        let snap = makeSnapshot(snapshotGeneration)
        latestSnapshot = snap
        statusContinuation?.yield(snap)
        return snap
    }

    // MARK: - Polling

    private func startPollingIfNeeded() {
        guard !isShutDown, pollingTask == nil, inclusionMode != .none else { return }

        pollingTask = Task {
            while !Task.isCancelled {
                try? await waitForNextPoll()
                if isStopped {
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
        guard !isShutDown else { return }
        stopPolling()
        startPollingIfNeeded()
    }

    // MARK: - Shutdown

    /// Ends the work of a closed window. Returns when the poll and every refresh that had begun have ended, for each
    /// caller and even if the caller is cancelled. Later events change nothing.
    func shutdown() async {
        isShutDown = true
        pollingTask?.cancel()
        activeFetches.forEach { $0.cancel() }
        statusContinuation?.finish()
        statusContinuation = nil
        // The handle stays until the poll has ended, so that another caller waits for it too.
        await pollingTask?.value
        pollingTask = nil
        // A refresh can also belong to an observer, or to a poll whose handle a mode change has cleared.
        if activeRefreshes > 0 {
            await withCheckedContinuation { continuation in
                refreshDrainWaiters.append(continuation)
                #if DEBUG
                    test_refreshDrainStarted?()
                #endif
            }
        }
    }

    #if DEBUG
        func test_setRefreshDrainStarted(_ callback: (@Sendable () -> Void)?) {
            test_refreshDrainStarted = callback
        }

        func test_setPollingWait(_ wait: @escaping @Sendable () async throws -> Void) {
            precondition(pollingTask == nil && !isShutDown)
            waitForNextPoll = wait
        }

        var test_pollingTask: Task<Void, Never>? {
            pollingTask
        }
    #endif

    // MARK: - Diff Generation

    private func ensureSnapshot(for rootPath: String, forceRefresh: Bool = false) async -> GitStatusSnapshot? {
        if !forceRefresh, let snap = latestSnapshot, snap.rootPath == rootPath {
            return snap
        }
        return await refresh(trigger: .explicitRefresh) ?? latestSnapshot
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
        guard !isStopped else { return nil }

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
