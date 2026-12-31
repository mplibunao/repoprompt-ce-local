import Foundation
@testable import RepoPromptApp
import RepoPromptShared
import XCTest

final class GitServiceSplitUnifiedDiffByFileRecoveryTests: XCTestCase {
    func testSplitUnifiedDiffByFileSeparatesModifiedRenameAndDeleteBlocks() {
        let diff = #"""
        warning: ignored preamble
        diff --git a/Sources/One.swift b/Sources/One.swift
        index 1111111..2222222 100644
        --- a/Sources/One.swift
        +++ b/Sources/One.swift
        @@ -1 +1 @@
        -old
        +new
        diff --git "a/Docs/Old Name.md" "b/Docs/New Name.md"
        similarity index 100%
        rename from "Docs/Old Name.md"
        rename to "Docs/New Name.md"
        diff --git a/Docs/Removed.md b/Docs/Removed.md
        deleted file mode 100644
        index 3333333..0000000
        --- a/Docs/Removed.md
        +++ /dev/null
        @@ -1 +0,0 @@
        -deleted
        """#.trimmingCharacters(in: .newlines)

        let perFile = GitService.splitUnifiedDiffByFile(diff)

        XCTAssertEqual(Set(perFile.keys), [
            "Sources/One.swift",
            "Docs/New Name.md",
            "Docs/Removed.md"
        ])
        XCTAssertFalse(perFile["Sources/One.swift"]?.contains("warning: ignored preamble") ?? true)
        XCTAssertFalse(perFile["Sources/One.swift"]?.contains("Docs/New Name.md") ?? true)
        XCTAssertTrue(perFile["Docs/New Name.md"]?.contains("rename to \"Docs/New Name.md\"") ?? false)
        XCTAssertTrue(perFile["Docs/Removed.md"]?.contains("+++ /dev/null") ?? false)
        XCTAssertFalse(perFile["Docs/Removed.md"]?.hasSuffix("\n") ?? true)
    }

    func testSplitUnifiedDiffByFileNormalizesNumberedNoIndexDotPrefixes() {
        let diff = #"""
        diff --git 1/./Nested/Second File.txt 2/./Nested/Second File.txt
        new file mode 100644
        index 0000000..2222222
        --- /dev/null
        +++ 2/./Nested/Second File.txt
        @@ -0,0 +1 @@
        +second
        """#.trimmingCharacters(in: .newlines)

        let normalized = GitService.normalizeBatchedUntrackedDiffPaths(diff)
        let perFile = GitService.splitUnifiedDiffByFile(normalized)

        XCTAssertTrue(normalized.contains("diff --git a/Nested/Second File.txt b/Nested/Second File.txt"))
        XCTAssertFalse(normalized.contains("1/./"))
        XCTAssertFalse(normalized.contains("2/./"))
        XCTAssertEqual(Set(perFile.keys), Set(["Nested/Second File.txt"]))
    }

    func testSplitUnifiedDiffByFileNormalizesMnemonicPrefixes() {
        let diff = #"""
        diff --git i/Sources/One.swift w/Sources/One.swift
        index 1111111..2222222 100644
        --- i/Sources/One.swift
        +++ w/Sources/One.swift
        @@ -1 +1 @@
        -old
        +new
        """#.trimmingCharacters(in: .newlines)

        let perFile = GitService.splitUnifiedDiffByFile(diff)

        XCTAssertEqual(Set(perFile.keys), Set(["Sources/One.swift"]))
    }

    func testSplitUnifiedDiffByFilePreservesUnpairedMnemonicLikeDirectories() {
        let diff = #"""
        diff --git w/Sources/One.swift w/Sources/One.swift
        index 1111111..2222222 100644
        --- w/Sources/One.swift
        +++ w/Sources/One.swift
        @@ -1 +1 @@
        -old
        +new
        """#.trimmingCharacters(in: .newlines)

        let perFile = GitService.splitUnifiedDiffByFile(diff)

        XCTAssertEqual(Set(perFile.keys), Set(["w/Sources/One.swift"]))
    }

    func testSplitUnifiedDiffByFileNormalizesNumberedPrefixesFromHeaderFallback() {
        let diff = #"""
        diff --git 1/./Artifacts/Output.bin 2/./Artifacts/Output.bin
        index 1111111..2222222 100644
        Binary files 1/./Artifacts/Output.bin and 2/./Artifacts/Output.bin differ
        """#.trimmingCharacters(in: .newlines)

        let perFile = GitService.splitUnifiedDiffByFile(diff)

        XCTAssertEqual(Set(perFile.keys), Set(["Artifacts/Output.bin"]))
    }
}

// MARK: - Revision operand validation

final class GitRevisionArgumentTests: XCTestCase {
    func testRefusesInvalidRevisionsAndAcceptsRevisions() {
        let sentence = "Invalid Git revision operand: expected a nonempty revision, not an option or control characters."
        for ref in ["-p", "--stat", "--", "-", " --stat", "", " \n", "HEAD\0tail", "HEAD\n"] {
            XCTAssertThrowsError(try GitRevisionArgument.validate(ref), ref.debugDescription) { error in
                XCTAssertTrue(error is GitRevisionArgument.InvalidRevision, ref.debugDescription)
                XCTAssertEqual(error.localizedDescription, sentence)
                XCTAssertEqual(String(describing: error), sentence)
            }
        }
        for ref in [
            "HEAD", "HEAD~1", "HEAD^!", "main..HEAD", "main...HEAD", "@{upstream}", "@{-1}",
            "HEAD@{yesterday}", "HEAD:README.md", "refs/tags/v1"
        ] {
            XCTAssertNoThrow(try GitRevisionArgument.validate(ref), ref)
        }
    }

    func testReadOperationsRefuseInvalidRevisionsBeforeGitStarts() async throws {
        let service = GitService(processSpawner: { _, _, _, _ in
            XCTFail("Git started before the revision was checked")
            throw UnexpectedSpawn()
        })
        let root = FileManager.default.temporaryDirectory
        var operations: [(name: String, run: () async throws -> Void)] = []

        var specs = [
            "--stat", "uncommitted:--stat", "mergebase:--stat", "uncommitted-mergebase:--stat",
            "staged:--stat", "staged-mergebase:--stat"
        ].map { GitDiffCompareSpec.parse($0) }
        for json in [#"{"kind":"revspec","spec":"--stat"}"#, #"{"kind":"staged","base":"--stat"}"#] {
            try specs.append(JSONDecoder().decode(GitDiffCompareSpec.self, from: Data(json.utf8)))
        }
        specs.append(.uncommitted(base: "--stat"))
        for spec in specs {
            operations.append(("changed files for \(spec.rawKey)", {
                _ = try await service.getChangedFilesStats(compare: spec, includeUntrackedWhenApplicable: true, at: root)
            }))
        }
        operations.append(("changed files for an empty base and no paths", {
            _ = try await service.getChangedFilesStats(
                compare: .uncommitted(base: ""), includeUntrackedWhenApplicable: true, paths: [], at: root
            )
        }))
        for paths: [String]? in [nil, ["README.md"], [String(repeating: "a", count: 140_000)]] {
            operations.append(("diff with \(paths?.first?.count ?? 0) path characters", {
                _ = try await service.getDiffRevspec("--stat", paths: paths, contextLines: 3, detectRenames: false, at: root)
            }))
        }
        operations += [
            ("getDiff", { _ = try await service.getDiff(from: "--stat", at: root) }),
            ("getDiff for files", { _ = try await service.getDiff(from: "--stat", for: ["README.md"], at: root) }),
            ("getMergeBase source", { _ = try await service.getMergeBase(sourceHead: "--stat", targetHead: "HEAD", at: root) }),
            ("getMergeBase target", { _ = try await service.getMergeBase(sourceHead: "HEAD", targetHead: "--stat", at: root) }),
            ("isAncestor ancestor", { _ = try await service.isAncestor("--stat", of: "HEAD", at: root) }),
            ("isAncestor descendant", { _ = try await service.isAncestor("HEAD", of: "--stat", at: root) }),
            ("commitInfo", { _ = try await service.commitInfo(ref: "--stat", at: root) }),
            ("getRefSHA", { _ = try await service.getRefSHA(at: root, ref: "--stat") }),
            ("changed files relative to a branch", {
                _ = try await service.getChangedFilesStats(relativeTo: .branch("--stat"), at: root)
            })
        ]

        for operation in operations {
            do {
                try await operation.run()
                XCTFail("Accepted an invalid revision: \(operation.name)")
            } catch {
                XCTAssertTrue(error is GitRevisionArgument.InvalidRevision, "\(operation.name): \(error)")
            }
        }
    }

    func testRevisionsRangesAndCompareAliasesStillRead() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "GitRevisionArgument")
        defer { fixture.cleanup() }
        let root = try fixture.makeRepository(named: "repo", files: ["README.md": "one\n"])
        try fixture.write("one\ntwo\n", to: "README.md", at: root)
        try fixture.stage("README.md", at: root)
        try fixture.commit("Second", at: root)
        // With a file of the same name, `HEAD` must still be read as the revision.
        try fixture.write("collision\n", to: "HEAD", at: root)

        let service = GitService()
        let info = try await service.commitInfo(ref: "HEAD", at: root)
        XCTAssertEqual(info.message, "Second")
        let resolved = try await service.getRefSHA(at: root, ref: "HEAD")
        XCTAssertEqual(resolved, info.sha)
        let unchanged = try await service.getChangedFilesStats(
            compare: .parse("uncommitted"), includeUntrackedWhenApplicable: false, at: root
        )
        XCTAssertTrue(unchanged.isEmpty)
        let patch = try await service.getDiffRevspec(
            "HEAD~1..HEAD", paths: ["README.md"], contextLines: 3, detectRenames: false, at: root
        )
        XCTAssertTrue(patch.contains("+two"), patch)
        for raw in [
            "HEAD~1..HEAD", "HEAD~1...HEAD", "HEAD^!", "back:1", "uncommitted:HEAD~1", "staged:HEAD~1",
            "mergebase:HEAD~1", "staged-mergebase:HEAD~1"
        ] {
            let files = try await service.getChangedFilesStats(
                compare: .parse(raw), includeUntrackedWhenApplicable: false, at: root
            )
            XCTAssertEqual(files.map(\.path), ["README.md"], raw)
        }
    }

    func testShowReadsTheCommitThatATagNames() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "GitRevisionArgumentTags")
        defer { fixture.cleanup() }
        let root = try fixture.makeRepository(named: "repo", files: ["README.md": "one\n"])
        try fixture.write("one\ntwo\n", to: "README.md", at: root)
        try fixture.stage("README.md", at: root)
        try fixture.commit("Tagged commit", at: root)
        let taggedCommit = try fixture.runGit(["rev-parse", "HEAD"], at: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try fixture.runGit(["-c", "tag.gpgSign=false", "tag", "-a", "annotated", "-m", "Release annotation"], at: root)
        try fixture.runGit(["-c", "tag.gpgSign=false", "tag", "lightweight"], at: root)
        try fixture.write("one\ntwo\nthree\n", to: "README.md", at: root)
        try fixture.stage("README.md", at: root)
        try fixture.commit("Later commit", at: root)

        let service = GitService()
        let backend = GitBackend(gitService: service)
        for ref in ["annotated", "lightweight"] {
            let metadata = try await service.commitInfo(ref: ref, at: root)
            XCTAssertEqual(metadata.sha, taggedCommit, ref)
            XCTAssertEqual(metadata.message, "Tagged commit", ref)
            // The app's show operation builds its diff from the commit ID that the backend returns.
            let info = try await backend.commitInfo(ref: ref, at: root)
            XCTAssertEqual(info.id, taggedCommit, ref)
            let compare = GitDiffCompareSpec.revspec("\(info.id)^!")
            let files = try await backend.getChangedFilesStats(
                compare: compare, includeUntrackedWhenApplicable: false, detectRenames: false, paths: nil, at: root
            )
            XCTAssertEqual(files.map(\.path), ["README.md"], ref)
            let patch = try await backend.getDiffText(
                compare: compare, paths: ["README.md"], contextLines: 3, detectRenames: false, at: root
            )
            XCTAssertTrue(patch.contains("+two"), ref)
            XCTAssertFalse(patch.contains("+three"), ref)
        }
        for ref in ["HEAD:README.md", "HEAD^{tree}", "missing-commit"] {
            do {
                _ = try await service.commitInfo(ref: ref, at: root)
                XCTFail("Read a commit from \(ref)")
            } catch {
                let message = (error as? GitService.GitError)?.message
                XCTAssertEqual(message?.hasPrefix("git show failed"), true, "\(ref): \(error)")
            }
        }
    }

    func testResolvingARevisionNeedsExactlyOne() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "GitRevisionArgumentResolve")
        defer { fixture.cleanup() }
        let root = try fixture.makeRepository(named: "repo", files: ["README.md": "one\n"])
        let firstCommit = try fixture.runGit(["rev-parse", "HEAD"], at: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try fixture.write("one\ntwo\n", to: "README.md", at: root)
        try fixture.stage("README.md", at: root)
        try fixture.commit("Second", at: root)

        let service = GitService()
        let resolved = try await service.getRefSHA(at: root, ref: "HEAD~1")
        XCTAssertEqual(resolved, firstCommit)
        do {
            let range = try await service.getRefSHA(at: root, ref: "HEAD~1..HEAD")
            XCTFail("Resolved a range to \(range)")
        } catch {
            XCTAssertTrue(error is GitService.GitError, "\(error)")
        }
    }

    func testCommitMetadataDoesNotDependOnTheSignatureSetting() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "GitRevisionArgumentSignature")
        defer { fixture.cleanup() }
        let root = try fixture.makeRepository(named: "repo", files: ["README.md": "one\n"])
        // Stands in for gpg, so that the test needs no key.
        try fixture.write(#"""
        #!/bin/sh
        cat > /dev/null
        case "$*" in
        *--verify*) echo "Signature report" >&2 ;;
        *) printf '\n[GNUPG:] SIG_CREATED \n' >&2; echo '-----BEGIN PGP SIGNATURE-----' ;;
        esac
        """#, to: "gpg-stub", at: fixture.sandbox)
        let stub = fixture.sandbox.appendingPathComponent("gpg-stub").path
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub)
        for (key, value) in [("gpg.format", "openpgp"), ("gpg.program", stub), ("log.showSignature", "true")] {
            try fixture.runGit(["config", key, value], at: root)
        }
        try fixture.runGit(["commit", "--allow-empty", "-S", "-m", "Signed"], at: root)

        let info = try await GitService().commitInfo(ref: "HEAD", at: root)
        XCTAssertEqual(info.sha, try fixture.runGit(["rev-parse", "HEAD"], at: root).trimmingCharacters(in: .newlines))
        XCTAssertEqual(info.message, "Signed")
    }

    private struct UnexpectedSpawn: Error {}
}
