import Foundation
import MCP

/// What one `git` or `manage_worktree` call sees of its workspace: the calling tab's roots and their repositories.
@MainActor
struct MCPRepositoryDiscovery {
    /// The repository of a call, and the workspace roots that it can stand for.
    struct RepositoryContext {
        let repo: GitRepoDescriptor
        let logicalRoots: [WorkspaceRootRef]

        /// The root that a change is recorded under. A change that is the same for each root needs no unique one.
        func logicalRoot(requiringUnique: Bool = true) throws -> WorkspaceRootRef {
            guard let first = logicalRoots.first else {
                throw MCPError.invalidParams("Resolved repository is not attached to a visible workspace root.")
            }
            guard !requiringUnique || logicalRoots.count == 1 else {
                let names = logicalRoots.map { MCPCreateTabWorktreeError.displayed($0.name) }
                throw MCPError.invalidParams(
                    "This repository is loaded under \(names.count) workspace roots: \(names.joined(separator: ", ")). "
                        + "Pass repo_root with the name or path of the root to use."
                )
            }
            return first
        }
    }

    /// A folder that the tab reads, and the repository that it is in.
    struct RootRepository {
        let lookupRoot: WorkspaceRootRef
        let repo: GitRepoDescriptor
        let backendKind: VCSBackendKind

        /// Whether the repository's folder is still a checkout. The lookup of a repository is cached.
        var isCheckout: Bool {
            VCSResolvedRepo(rootURL: repo.rootURL, backendKind: backendKind).isCheckout
        }
    }

    let declaredRepoPaths: [String]
    let lookupContext: WorkspaceLookupContext
    /// The tab's worktrees, in the order of the workspace roots that they replace. Several can share a folder.
    let worktrees: [WorkspaceRootBindingProjection.BoundRoot]
    /// The folders that the tab reads, in the workspace's order. A worktree has the place and the name of its first root.
    let lookupRoots: [WorkspaceRootRef]
    /// The repository of each of `lookupRoots` that is in one.
    let rootRepositories: [RootRepository]
    /// The repositories of `rootRepositories`, each checkout once.
    let allRepos: [GitRepoDescriptor]

    /// `lookupContext` is a usable view of the calling tab, and `loadedRoots` are its roots in any order.
    init(
        declaredRepoPaths: [String],
        lookupContext: WorkspaceLookupContext,
        loadedRoots: [WorkspaceRootRef],
        bindingResolver: MCPWorktreeBindingResolver
    ) async {
        self.declaredRepoPaths = declaredRepoPaths
        self.lookupContext = lookupContext
        let ordered = { Self.inWorkspaceOrder($0, declaredRepoPaths: declaredRepoPaths) }
        worktrees = ordered(lookupContext.bindingProjection?.logicalRootRefs ?? []).compactMap(lookupContext.worktree(for:))
        let roots = ordered(loadedRoots.flatMap(lookupContext.logicalRoots(forLookupRoot:)))
        var seenFolders = Set<String>()
        lookupRoots = roots.map { root in
            let folder = lookupContext.worktree(for: root)?.physicalRoot
            return folder.map { WorkspaceRootRef(id: $0.id, name: root.name, fullPath: $0.fullPath) } ?? root
        }.filter { seenFolders.insert($0.standardizedFullPath).inserted }
        rootRepositories = await bindingResolver.rootRepositories(lookupRoots).map {
            RootRepository(lookupRoot: $0.logicalRoot, repo: $0.repo, backendKind: $0.backendKind)
        }
        var seenRepos = Set<String>()
        allRepos = rootRepositories.map(\.repo).filter { seenRepos.insert($0.rootPath.lowercased()).inserted }
    }

    /// The root folders of the workspace of the calling tab, or of the window's current one for a call without a tab.
    static func declaredRepoPaths(
        for route: MCPServerViewModel.TabContextSnapshot?, in workspaceManager: WorkspaceManagerViewModel
    ) -> [String] {
        guard let workspaceID = route?.workspaceID else { return workspaceManager.activeWorkspace?.repoPaths ?? [] }
        return workspaceManager.workspaces.first { $0.id == workspaceID }?.repoPaths ?? []
    }

    /// Workspace roots in the order in which the workspace lists them.
    private static func inWorkspaceOrder(_ roots: [WorkspaceRootRef], declaredRepoPaths: [String]) -> [WorkspaceRootRef] {
        let declared = declaredRepoPaths.map(GitRepoRootAuthorization.canonicalPath)
        return roots.map { root in
            let place = declared.firstIndex(of: GitRepoRootAuthorization.canonicalPath(root.standardizedFullPath))
            return (place: place ?? declared.count, root: root)
        }
        .sorted { ($0.place, $0.root.standardizedFullPath) < ($1.place, $1.root.standardizedFullPath) }
        .map(\.root)
    }

    /// The workspace roots that the folders of `rows` stand for, in the workspace's order.
    func logicalRoots(forRootRepositories rows: [RootRepository]) -> [WorkspaceRootRef] {
        let logicalRoots = rows.flatMap { lookupContext.logicalRoots(forLookupRoot: $0.lookupRoot) }
        return Self.inWorkspaceOrder(logicalRoots, declaredRepoPaths: declaredRepoPaths)
    }

    /// The workspace roots in the checkout `repo`.
    func logicalRoots(of repo: GitRepoDescriptor) -> [WorkspaceRootRef] {
        logicalRoots(forRootRepositories: rootRepositories.filter { MCPWorktreeBindingResolver.samePath($0.repo.rootPath, repo.rootPath) })
    }

    /// The workspace roots in every checkout of the repository of `repo`, those of `repo` itself first.
    func logicalRoots(inRepositoryOf repo: GitRepoDescriptor) -> [WorkspaceRootRef] {
        let own = logicalRoots(of: repo)
        guard let gitDirectory = GitRepositoryLayoutResolver.commonGitDirectory(ofCheckoutAt: repo.rootURL) else { return own }
        let all = logicalRoots(forRootRepositories: rootRepositories(sharingCommonGitDirectory: gitDirectory))
        return own + all.filter { !own.contains($0) }
    }

    /// The repository of a worktree that is named without one: its own checkout if that is loaded, or else the first
    /// loaded one in the workspace's order. The workspace roots are those in every checkout.
    func context(for worktree: GitWorktreeDescriptor) -> RepositoryContext {
        let gitDirectory = GitRepoRootAuthorization.canonicalPath(worktree.repository.commonGitDir)
        let roots = rootRepositories(sharingCommonGitDirectory: gitDirectory)
        let root = roots.first { MCPWorktreeBindingResolver.samePath($0.repo.rootPath, worktree.path) } ?? roots.first
        let repo = root?.repo ?? GitRepoDescriptor(rootURL: URL(fileURLWithPath: worktree.path))
        return .init(repo: repo, logicalRoots: logicalRoots(forRootRepositories: roots))
    }

    private func rootRepositories(sharingCommonGitDirectory directory: String) -> [RootRepository] {
        rootRepositories.filter {
            GitRepositoryLayoutResolver.commonGitDirectory(ofCheckoutAt: $0.repo.rootURL) == directory
        }
    }

    /// The checkout that `repo_key` names.
    func repository(forKey key: String) throws -> GitRepoDescriptor {
        guard let match = allRepos.first(where: { $0.repoKey == key }) else {
            throw MCPError.invalidParams("repo_key not found: \(key). Available: \(allRepos.map(\.repoKey).joined(separator: ", "))")
        }
        return match
    }

    /// `rawToken` for `GitRepoTargetResolver`, and the workspace roots that it names before its tree specifier, if any.
    /// Both tools trim the token first.
    /// The first root that the workspace lists gives a name its meaning. A root without a worktree keeps its own folder,
    /// also inside a root that has one. Any other path is translated like one of the file tools.
    func repoRootToken(_ rawToken: String) -> (token: String, roots: [WorkspaceRootRef]) {
        guard !rawToken.hasPrefix("@") else { return (rawToken, []) }
        let name = GitRepoTargetResolver.repositoryPrefix(of: rawToken)
        let specifier = rawToken.dropFirst(name.count)
        guard let root = MCPWorktreeBindingResolver.explicitLogicalRoot(for: name, in: logicalRoots(forRootRepositories: rootRepositories)) else {
            let path = lookupContext.translateInputPath(name)
            return (path + specifier, logicalRoots(at: path))
        }
        let folder = lookupContext.worktree(for: root)?.physicalRoot
        // A worktree's folder can be named like a specifier, as in `/work/app@main`. An explicit one keeps it whole.
        return (folder.map { $0.standardizedFullPath + (specifier.isEmpty ? "@current" : specifier) } ?? rawToken, [root])
    }

    /// The workspace roots that a path means: the one whose folder it is, or else those around it, or else all in its checkout.
    private func logicalRoots(at path: String) -> [WorkspaceRootRef] {
        guard path.hasPrefix("/") || path.hasPrefix("~"),
              let checkout = GitRepositoryLayoutResolver.checkoutFolder(containing: GitRepoRootAuthorization.canonicalPath(path))
        else { return [] }
        let roots = rootRepositories.filter { MCPWorktreeBindingResolver.samePath($0.repo.rootPath, checkout.path) }
        let around = roots.filter { GitRepoRootAuthorization.isPathWithinAuthorizedRoots(path, roots: [$0.lookupRoot.standardizedFullPath]) }
        let exact = around.filter { MCPWorktreeBindingResolver.samePath($0.lookupRoot.standardizedFullPath, path) }
        return logicalRoots(forRootRepositories: [exact, around].first { !$0.isEmpty } ?? roots)
    }
}
