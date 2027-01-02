import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class OracleProjectAccessTests: XCTestCase {
    func testInAWorktreeTabTheFolderIsTheWorktree() async throws {
        let store = WorkspaceFileContextStore()
        let mainCheckout = try await loadRoot(into: store, name: "OracleMainCheckout", kind: .primaryWorkspace)
        let worktree = try await loadRoot(into: store, name: "OracleTabWorktree", kind: .sessionWorktree)

        let access = await OracleProjectAccess.make(
            tabLookupContext: worktreeTab(replacing: mainCheckout, with: worktree),
            store: store,
            contentRecords: []
        )

        XCTAssertEqual(
            access?.roots,
            [OracleProjectAccess.Root(physicalPath: worktree.standardizedFullPath, logicalPath: mainCheckout.standardizedFullPath)]
        )
    }

    func testOtherSessionsWorktreesAndGitDataAreNotTheProject() async throws {
        let store = WorkspaceFileContextStore()
        let workspaceRoot = try await loadRoot(into: store, name: "OracleWorkspaceRoot", kind: .primaryWorkspace)
        _ = try await loadRoot(into: store, name: "OracleOtherSessionsWorktree", kind: .sessionWorktree)
        _ = try await loadRoot(into: store, name: "OracleGitData", kind: .workspaceGitData)

        let discoveryRun = WorkspaceLookupContext(rootScope: .visibleWorkspacePlusGitData, bindingProjection: nil)
        for (label, context) in [("no tab context", nil), ("discovery run", discoveryRun)] as [(String, WorkspaceLookupContext?)] {
            let access = await OracleProjectAccess.make(tabLookupContext: context, store: store, contentRecords: [])

            XCTAssertEqual(access?.roots.map(\.physicalPath), [workspaceRoot.standardizedFullPath], label)
        }
    }

    func testTheWorkingFolderIsTheRootWithTheMostSelectedFiles() {
        let rootA = "/work/a", rootB = "/work/b"
        let cases: [(label: String, mappings: [String], files: [String], roots: [String])] = [
            ("most files in the second root", [rootA, rootB], ["/work/a/1", "/work/b/1", "/work/b/2"], [rootB, rootA]),
            ("a tie keeps the workspace order", [rootA, rootB], ["/work/a/1", "/work/b/1"], [rootA, rootB]),
            ("no selected files", [rootA, rootB], [], [rootA, rootB]),
            ("a nested root's files are its own", ["/work", rootA], ["/work/x", "/work/a/1", "/work/a/2"], [rootA, "/work"])
        ]
        for testCase in cases {
            let entries = testCase.files.map { path in
                let file = WorkspaceFileRecord(rootID: UUID(), name: "f", relativePath: "f", fullPath: path, parentFolderID: nil)
                return ResolvedPromptFileEntry(file: file, loadedContent: "content")
            }
            let access = OracleProjectAccess.make(
                mappings: testCase.mappings.map { DomainMutationPhysicalRootMapping(canonicalRoot: $0, physicalRoot: $0) },
                contentRecords: PromptPackagingService.generateFileBlocksDetailed(
                    files: entries,
                    filePathDisplay: .full,
                    codemapPresentation: .empty
                )
            )
            XCTAssertEqual(access?.roots.map(\.physicalPath), testCase.roots, testCase.label)
        }
    }

    private func loadRoot(
        into store: WorkspaceFileContextStore,
        name: String,
        kind: WorkspaceRootKind
    ) async throws -> WorkspaceRootRecord {
        let folder = try makeTestDirectory(name: name)
        try "let x = 1\n".write(to: folder.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
        return try await store.loadRoot(path: folder.path, kind: kind)
    }

    private func worktreeTab(replacing mainCheckout: WorkspaceRootRecord, with worktree: WorkspaceRootRecord) -> WorkspaceLookupContext {
        let binding = AgentSessionWorktreeBinding(
            id: "oracle-bind",
            repositoryID: "oracle-repository",
            repoKey: "oracle",
            logicalRootPath: mainCheckout.standardizedFullPath,
            logicalRootName: mainCheckout.name,
            worktreeID: "oracle-worktree",
            worktreeRootPath: worktree.standardizedFullPath,
            worktreeName: worktree.name,
            branch: "feature/oracle",
            head: "abcdef",
            visualLabel: "oracle",
            visualColorHex: "#3366FF",
            boundAt: Date(timeIntervalSinceReferenceDate: 123),
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [WorkspaceRootBindingProjection.BoundRoot(
                logicalRoot: WorkspaceRootRef(id: mainCheckout.id, name: mainCheckout.name, fullPath: mainCheckout.standardizedFullPath),
                physicalRoot: WorkspaceRootRef(id: worktree.id, name: worktree.name, fullPath: worktree.standardizedFullPath),
                binding: binding
            )]
        )
        return WorkspaceLookupContext(rootScope: projection.lookupRootScope, bindingProjection: projection)
    }
}
