import Foundation
import MCP

/// The repository of a call that names none: the calling tab's only worktree, or else the workspace's first root.
/// Load order never decides, because roots load in parallel.
enum WorkspaceDefaultGitRepositoryElection {
    /// Why there is no default, as errors for the agent. They clean the names of roots themselves.
    enum Refusal {
        static let noRoots = MCPError.invalidParams(
            "The workspace has no root folders, so there is no default repository. Add a folder to the workspace."
        )

        static func severalWorktrees(roots: [(name: String, repoKey: String?)]) -> MCPError {
            let entries = roots.map { displayed($0.name) + ($0.repoKey.map { " (repo_key \($0))" } ?? "") }
            return .invalidParams(
                "This tab has worktrees for \(roots.count) workspace roots, so it has no default repository: "
                    + "\(entries.joined(separator: ", ")). Pass repo_root with a root's name, pass repo_key, or name a "
                    + "worktree with @id:<worktree_id> or @branch:<branch>. @main, @current, and @wt need a default repository."
            )
        }

        static func firstRootOutsideRepository(root: String, rootsWithRepository: [String]) -> MCPError {
            .invalidParams(
                "The workspace's first root '\(displayed(root))' isn't in a Git repository, so there is no default repository, "
                    + "and no other root is used instead. "
                    + (rootsWithRepository.isEmpty
                        ? "No loaded root is in a Git repository."
                        : "Pass repo_root with one of these roots: \(rootsWithRepository.map(displayed).joined(separator: ", ")).")
            )
        }

        static func firstRootNotLoaded(root: String) -> MCPError {
            .internalError(
                "Retryable default_repository_not_loaded: The workspace's first root '\(displayed(root))' isn't loaded, so there is "
                    + "no default repository, and no other root is used instead. Retry if the workspace is still opening. "
                    + "Otherwise pass repo_root or repo_key."
            )
        }

        static func worktreeLostItsCheckout(root: String) -> MCPError {
            .invalidParams(
                "This tab's worktree for root '\(displayed(root))' is no longer a Git checkout of its own, so there is no default "
                    + "repository. Tell the user that the worktree needs repair. To use another repository, pass repo_root or repo_key."
            )
        }

        private static func displayed(_ name: String) -> String {
            MCPCreateTabWorktreeError.displayed(name)
        }
    }

    /// Runs `attempt` without a default repository. Only if it needs one, asks `chooseDefault` and runs `attempt` again.
    @MainActor
    static func resolve<Default, Resolved>(
        _ attempt: @MainActor (Default?) async throws -> Resolved,
        orWithDefault chooseDefault: @MainActor () throws -> Default
    ) async throws -> Resolved {
        do {
            return try await attempt(nil)
        } catch is GitRepoTargetResolver.DefaultRepositoryRequired {
            return try await attempt(chooseDefault())
        }
    }

    @MainActor
    static func elect(in discovery: MCPRepositoryDiscovery) throws -> MCPRepositoryDiscovery.RepositoryContext {
        func repository(of root: WorkspaceRootRef) -> GitRepoDescriptor? {
            discovery.rootRepositories.first {
                $0.lookupRoot.standardizedFullPath == root.standardizedFullPath && $0.isCheckout
            }?.repo
        }
        guard let worktree = discovery.worktrees.first else {
            guard let firstPath = discovery.declaredRepoPaths.first else { throw Refusal.noRoots }
            let path = GitRepoRootAuthorization.canonicalPath(firstPath)
            guard let root = discovery.lookupRoots.first(where: {
                GitRepoRootAuthorization.canonicalPath($0.standardizedFullPath) == path
            }) else {
                throw Refusal.firstRootNotLoaded(root: (firstPath as NSString).lastPathComponent)
            }
            guard let repository = repository(of: root) else {
                let others = discovery.lookupRoots.filter { repository(of: $0) != nil }.map(\.name)
                throw Refusal.firstRootOutsideRepository(root: root.name, rootsWithRepository: others)
            }
            return .init(repo: repository, logicalRoots: [root])
        }
        guard discovery.worktrees.count == 1 else {
            throw Refusal.severalWorktrees(roots: discovery.worktrees.map {
                (name: $0.logicalRoot.name, repoKey: repository(of: $0.physicalRoot)?.repoKey)
            })
        }
        guard let repository = repository(of: worktree.physicalRoot), isOwnCheckout(repository, of: worktree) else {
            throw Refusal.worktreeLostItsCheckout(root: worktree.logicalRoot.name)
        }
        return .init(repo: repository, logicalRoots: [worktree.logicalRoot])
    }

    /// A worktree without its own Git link resolves to the repository around its folder, such as the main checkout. That
    /// one is another repository than the workspace root's, or has the folder at another place.
    private static func isOwnCheckout(
        _ repository: GitRepoDescriptor, of worktree: WorkspaceRootBindingProjection.BoundRoot
    ) -> Bool {
        let rootPath = worktree.logicalRoot.standardizedFullPath
        guard !GitRepoRootAuthorization.isPathWithinAuthorizedRoots(rootPath, roots: [repository.rootPath]),
              let subfolder = repository.relativePath(for: worktree.physicalRoot.standardizedFullPath)
        else { return false }
        guard !subfolder.isEmpty else { return true }
        guard let rootsCheckout = GitRepositoryLayoutResolver.checkoutFolder(containing: rootPath),
              rootsCheckout.appendingPathComponent(subfolder).path == rootPath
        else { return false }
        return GitRepositoryLayoutResolver.commonGitDirectory(ofCheckoutAt: rootsCheckout)
            == GitRepositoryLayoutResolver.commonGitDirectory(ofCheckoutAt: repository.rootURL)
    }
}
