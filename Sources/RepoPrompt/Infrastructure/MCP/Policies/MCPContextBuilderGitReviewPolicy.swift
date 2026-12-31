import Foundation

enum MCPContextBuilderGitReviewOperation: String {
    case status, diff, log, show, blame
}

struct MCPContextBuilderGitPublicationFence {
    let target: ContextBuilderReviewTarget
}

struct MCPContextBuilderGitReviewAdmission {
    let target: ContextBuilderReviewTarget?
    let implicitRepositories: [GitRepoDescriptor]?
    let preferredDefaultRepository: GitRepoDescriptor?
    let publicationFence: MCPContextBuilderGitPublicationFence?

    /// The default for a selector such as `@main` in a run with a frozen target, or nil without one. If the frozen
    /// checkout is gone, no other repository replaces it.
    func frozenDefaultRepository() throws -> GitRepoDescriptor? {
        guard target != nil else { return nil }
        guard let preferredDefaultRepository else { throw MCPContextBuilderGitReviewPolicyError.frozenDefaultUnavailable }
        return preferredDefaultRepository
    }
}

struct MCPContextBuilderGitPublishedOutcome {
    let repository: GitRepoDescriptor
    let manifest: GitDiffSnapshotManifest?
    let hasPublishedArtifacts: Bool
}

enum MCPContextBuilderGitReviewPolicyError: Equatable, LocalizedError {
    case targetDeferred
    /// The run froze no target, so only explicit calls that publish nothing are admitted.
    case targetNotFrozen(ContextBuilderReviewTargetUnavailableReason)
    case targetUnavailable(ContextBuilderReviewTargetUnavailableReason)
    case frozenDefaultUnavailable
    case publicationOutsideFrozenTarget
    case implicitMultiRepositoryOperation
    case publishedRepositoryMismatch
    case incompletePublishedMetadata
    case publishedOutcomeMismatch
    case publishedCheckoutMismatch

    var errorDescription: String? {
        switch self {
        case .targetDeferred:
            "Context Builder chooses the review repository when discovery finishes. \(Self.explicitInspectionGuidance)"
        case let .targetNotFrozen(reason):
            "\(reason.localizedDescription) \(Self.explicitInspectionGuidance)"
        case let .targetUnavailable(reason):
            reason.localizedDescription
        case .frozenDefaultUnavailable:
            "\(ContextBuilderReviewTargetUnavailableReason.checkoutIdentityChanged.localizedDescription) "
                + "Name a repository with repo_key, or with a root's name in repo_root, and omit artifacts."
        case .publicationOutsideFrozenTarget:
            "Context Builder Git artifacts may only be published for the frozen selected repository target."
        case .implicitMultiRepositoryOperation:
            "The frozen Context Builder selection owns multiple repositories; specify repo_root or repo_key for this operation."
        case .publishedRepositoryMismatch:
            "Published Git artifact repository did not match the frozen Context Builder target."
        case .incompletePublishedMetadata:
            "Published Git artifact metadata was incomplete for the frozen Context Builder target."
        case .publishedOutcomeMismatch:
            "Published Git artifact outcomes did not match the frozen Context Builder target."
        case .publishedCheckoutMismatch:
            "Published Git artifact checkout did not match its requested frozen Context Builder target."
        }
    }

    private static let explicitInspectionGuidance =
        "Pass repo_root or repo_key, and omit artifacts."
}

struct MCPContextBuilderGitReviewPolicy {
    func admit(
        resolution: ContextBuilderReviewTargetResolution?,
        hasExplicitSelector: Bool,
        requestsArtifactPublication: Bool,
        operation: MCPContextBuilderGitReviewOperation,
        allRepositories: [GitRepoDescriptor],
        store: WorkspaceFileContextStore
    ) async throws -> MCPContextBuilderGitReviewAdmission {
        guard let resolution else {
            return MCPContextBuilderGitReviewAdmission(
                target: nil,
                implicitRepositories: nil,
                preferredDefaultRepository: nil,
                publicationFence: nil
            )
        }

        let target: ContextBuilderReviewTarget
        switch resolution {
        case let .available(availableTarget):
            if let reason = await ContextBuilderReviewTargetResolver().revalidate(
                availableTarget,
                store: store
            ) {
                throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(reason)
            }
            target = availableTarget
        case .deferred:
            guard hasExplicitSelector, !requestsArtifactPublication else {
                throw MCPContextBuilderGitReviewPolicyError.targetDeferred
            }
            return MCPContextBuilderGitReviewAdmission(
                target: nil,
                implicitRepositories: nil,
                preferredDefaultRepository: nil,
                publicationFence: nil
            )
        case let .unavailable(reason):
            guard hasExplicitSelector, !requestsArtifactPublication else {
                throw MCPContextBuilderGitReviewPolicyError.targetNotFrozen(reason)
            }
            return MCPContextBuilderGitReviewAdmission(
                target: nil,
                implicitRepositories: nil,
                preferredDefaultRepository: nil,
                publicationFence: nil
            )
        }

        let preferredDefaultRepository = allRepositories.first(where: target.primaryCheckout.matches)
        let implicitRepositories: [GitRepoDescriptor]?
        if hasExplicitSelector {
            implicitRepositories = nil
        } else {
            guard let repositories = target.repositories(from: allRepositories), !repositories.isEmpty else {
                throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(.checkoutIdentityChanged)
            }
            if repositories.count > 1, operation != .status, operation != .diff {
                throw MCPContextBuilderGitReviewPolicyError.implicitMultiRepositoryOperation
            }
            implicitRepositories = repositories
        }

        return MCPContextBuilderGitReviewAdmission(
            target: target,
            implicitRepositories: implicitRepositories,
            preferredDefaultRepository: preferredDefaultRepository,
            publicationFence: requestsArtifactPublication
                ? MCPContextBuilderGitPublicationFence(target: target)
                : nil
        )
    }

    func validatePublicationRepositories(
        _ repositories: [GitRepoDescriptor],
        fence: MCPContextBuilderGitPublicationFence
    ) throws {
        guard repositories.allSatisfy(fence.target.contains) else {
            throw MCPContextBuilderGitReviewPolicyError.publicationOutsideFrozenTarget
        }
    }

    func validatePublishedOutcomes(
        _ outcomes: [MCPContextBuilderGitPublishedOutcome],
        publishedArtifactSetCount: Int,
        fence: MCPContextBuilderGitPublicationFence,
        store: WorkspaceFileContextStore
    ) async throws {
        var matchedTargets: [ContextBuilderReviewCheckoutTarget] = []
        for outcome in outcomes {
            switch (outcome.manifest, outcome.hasPublishedArtifacts) {
            case (nil, false):
                continue
            case let (.some(manifest), true):
                guard let target = fence.target.checkout(matching: outcome.repository) else {
                    throw MCPContextBuilderGitReviewPolicyError.publishedRepositoryMismatch
                }
                guard target.matches(manifest) else {
                    throw MCPContextBuilderGitReviewPolicyError.publishedCheckoutMismatch
                }
                matchedTargets.append(target)
            case (nil, true), (.some, false):
                throw MCPContextBuilderGitReviewPolicyError.incompletePublishedMetadata
            }
        }

        guard matchedTargets.count == publishedArtifactSetCount else {
            throw MCPContextBuilderGitReviewPolicyError.publishedOutcomeMismatch
        }
        guard Set(matchedTargets.map(\.identityKey)).count == matchedTargets.count else {
            throw MCPContextBuilderGitReviewPolicyError.publishedCheckoutMismatch
        }
        if let reason = await ContextBuilderReviewTargetResolver().revalidate(fence.target, store: store) {
            throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(reason)
        }
    }
}
