import Foundation
@testable import RepoPromptApp
import XCTest

/// Two repositories without Git: `beta` is listed first, and each has a second worktree.
final class GitRepoTargetResolverDefaultTests: XCTestCase {
    private let alpha = GitRepoDescriptor(rootURL: URL(fileURLWithPath: "/work/alpha"))
    private let beta = GitRepoDescriptor(rootURL: URL(fileURLWithPath: "/work/beta"))
    private lazy var roots = [beta, alpha].map { WorkspaceRootRef(id: UUID(), name: $0.displayName, fullPath: $0.rootPath) }
    private lazy var resolver = GitRepoTargetResolver(dependencies: .init(
        resolveRepo: { [alpha, beta] url in [alpha, beta].first { $0.contains(absolutePath: url.path) } },
        listWorktrees: { repo in
            let identity = GitWorktreeRepositoryIdentity(
                repositoryID: repo.displayName, repoKey: repo.repoKey, displayName: repo.displayName,
                commonGitDir: "\(repo.rootPath)/.git", mainWorktreeRoot: repo.rootPath
            )
            return ["", "-linked"].map { suffix in
                let name = repo.displayName + suffix
                return GitWorktreeDescriptor(
                    worktreeID: "id-\(name)", repository: identity, path: "/work/\(name)", gitDir: nil, name: name,
                    branch: "\(name)-branch", head: nil, isMain: suffix.isEmpty, isCurrent: suffix.isEmpty, isDetached: false,
                    isLocked: false, lockReason: nil, isPrunable: false, prunableReason: nil
                )
            }
        }
    ))

    /// The paths of the repositories, "needs a default", or the text of the refusal.
    private func repositories(_ tokens: [String]?, defaultRepo: GitRepoDescriptor? = nil) async -> String {
        await outcome {
            try await resolver.resolveRepoRoots(
                explicitRootTokens: tokens, allRepos: [beta, alpha], visibleRoots: roots, defaultRepo: defaultRepo
            ).map(\.rootPath).joined(separator: ", ")
        }
    }

    private func worktree(_ selector: String?) async -> String {
        await outcome {
            try await resolver.resolveWorktree(selector: selector, repo: nil, allRepos: [beta, alpha]).worktreeID
        }
    }

    private func outcome(_ resolve: () async throws -> String) async -> String {
        do {
            return try await resolve()
        } catch is GitRepoTargetResolver.DefaultRepositoryRequired {
            return "needs a default"
        } catch {
            return error.localizedDescription
        }
    }

    func testRelativeSelectorsWithoutADefaultAskForOneAndNeverUseTheFirstRepository() async {
        for token in ["", " ", "@main", "@primary", "@main:beta-linked-branch", "@current", "@wt", "@worktree"] {
            let result = await repositories([token])
            XCTAssertEqual(result, "needs a default", "repo_root '\(token)'")
        }
        let omitted = await repositories(nil)
        XCTAssertEqual(omitted, "needs a default")
        for selector in [nil, "@main", "@primary", "@main:beta-linked-branch", "@current", "@wt", "@worktree"] {
            let result = await worktree(selector)
            XCTAssertEqual(result, "needs a default", "worktree '\(selector ?? "-")'")
        }
    }

    func testAListReportsAnInvalidRepositoryBeforeItAsksForADefault() async {
        let unknown = "No repo found matching 'unknown'. Available root names: beta, alpha"
        let rows: [(tokens: [String], defaultRepo: GitRepoDescriptor?, expected: String)] = [
            (["@main", "unknown"], nil, unknown),
            (["beta", "@main"], nil, "needs a default"),
            (["beta", "@main", "/work/beta"], alpha, "/work/beta, /work/alpha")
        ]
        for row in rows {
            let result = await repositories(row.tokens, defaultRepo: row.defaultRepo)
            XCTAssertEqual(result, row.expected, "\(row.tokens)")
        }
    }

    func testSelectorsThatNameARepositoryOrAWorktreeNeedNoDefault() async {
        let unsupported = "selector '@wt:alpha-branch' is not supported."
        for (token, expected) in [
            ("alpha", "/work/alpha"), ("/work/alpha", "/work/alpha"), ("alpha@main", "/work/alpha"),
            ("alpha@branch:alpha-linked-branch", "/work/alpha-linked"), ("@id:id-alpha-linked", "/work/alpha-linked"),
            ("@branch:alpha-linked-branch", "/work/alpha-linked"), ("alpha-linked", "/work/alpha-linked"),
            ("@wt:alpha-branch", "repo_root \(unsupported) Use '@main:alpha-branch' to target a worktree by branch or omit the branch.")
        ] {
            let result = await repositories([token])
            XCTAssertEqual(result, expected, "repo_root '\(token)'")
        }
        for (selector, expected) in [
            ("@id:id-alpha-linked", "id-alpha-linked"), ("@branch:alpha-linked-branch", "id-alpha-linked"),
            ("alpha-linked", "id-alpha-linked"), ("/work/alpha-linked", "id-alpha-linked"),
            ("@wt:alpha-branch", "worktree \(unsupported) Use '@branch:alpha-branch' to target a worktree by branch or omit the branch.")
        ] {
            let result = await worktree(selector)
            XCTAssertEqual(result, expected, "worktree '\(selector)'")
        }
    }
}
