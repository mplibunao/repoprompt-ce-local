import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class AntigravityOraclePromptTests: XCTestCase {
    /// A worktree whose packed paths are shown under the main checkout, as in a worktree tab.
    private let worktree = "/work/wt"
    private let mainCheckout = "/work/main"
    private var budget: Int {
        AntigravityOraclePrompt.byteLimit
    }

    func testAFollowUpWithinTheLimitKeepsTheHistoryAndPutsTheContextBeforeTheLastQuestion() throws {
        let message = message(
            files: [("\(worktree)/a.txt", "small file", nil)],
            fileTree: "map marker",
            gitDiff: "diff marker",
            history: [
                ConversationEntry(role: .user, content: "What does it do?"),
                ConversationEntry(role: .assistant, content: "It parses dates.")
            ]
        )
        let note = try XCTUnwrap(message.projectAccess).note

        let prompt = try AntigravityOraclePrompt.make(for: message)

        XCTAssertEqual(prompt.text, """
        Answer the question.

        User: What does it do?

        Assistant: It parses dates.

        User: <file_tree>
        map marker
        </file_tree>

        <file_contents>
        File: \(mainCheckout)/a.txt
        ```txt
        small file
        ```

        </file_contents>

        <git_diff>
        diff marker
        </git_diff>

        \(note)

        <user_instructions>
        Why does it fail?
        </user_instructions>
        """)
        XCTAssertNil(prompt.privateFolder)
        XCTAssertEqual(prompt.workingFolder, worktree)
        XCTAssertEqual(prompt.additionalFolders, [])
    }

    func testTheLimitIsCountedInUTF8Bytes() throws {
        let content = String(repeating: "🙂", count: budget / 3)
        XCTAssertLessThan(content.count, budget)

        let prompt = try AntigravityOraclePrompt.make(for: message(files: [("\(worktree)/a.txt", content, nil)]))

        XCTAssertFalse(prompt.text.contains(content))
        XCTAssertLessThanOrEqual(prompt.text.utf8.count, budget)
    }

    func testSelectedFilesAreListedWithThePackedRanges() throws {
        let numberedLines = (1 ... 250).map { "line \($0) " + String(repeating: "beta ", count: 80) }.joined(separator: "\n")
        let prompt = try AntigravityOraclePrompt.make(for: message(
            files: [
                ("\(worktree)/a.txt", String(repeating: "alpha ", count: budget / 6), nil),
                ("\(worktree)/unreadable.bin", nil, nil),
                (
                    "\(worktree)/b.txt",
                    numberedLines,
                    [LineRange(start: 10, end: 80), LineRange(start: 120, end: 200), LineRange(start: 240, end: 400)]
                ),
                ("/elsewhere/c.txt", "outside marker", nil)
            ],
            fileTree: "map marker",
            gitDiff: "diff marker"
        ))

        XCTAssertLessThanOrEqual(prompt.text.utf8.count, budget)
        XCTAssertNil(prompt.privateFolder)
        XCTAssertFalse(prompt.text.contains("alpha alpha"))
        XCTAssertFalse(prompt.text.contains("beta beta"))
        XCTAssertTrue(prompt.text.contains("- \(worktree)/a.txt\n"))
        XCTAssertTrue(prompt.text.contains("- \(worktree)/b.txt (lines 10-80, 120-200, 240-250)\n"))
        XCTAssertTrue(prompt.text.contains("- /elsewhere/c.txt\n"))
        XCTAssertFalse(prompt.text.contains("outside marker"))
        XCTAssertFalse(prompt.text.contains("unreadable.bin"))
        for kept in ["map marker", "diff marker"] {
            XCTAssertTrue(prompt.text.contains(kept), kept)
        }
    }

    func testTheFileMapAndDiffAreWrittenToAPrivateFolderThatCanBeRemoved() throws {
        let fileMap = "map ü\n" + String(repeating: "Sources/Feature/File.swift\n", count: budget / 40)
        let diff = "diff ü\n" + String(repeating: "+ added line\n", count: budget / 20)
        for disabled in [[], [PromptSection.fileContents]] as [Set<PromptSection>] {
            let label = "disabled sections: \(disabled)"
            let prompt = try AntigravityOraclePrompt.make(
                for: message(
                    files: [("\(worktree)/a.txt", "small file", nil)],
                    fileTree: fileMap,
                    gitDiff: diff,
                    disabledSections: disabled,
                    otherRoots: [DomainMutationPhysicalRootMapping(canonicalRoot: "/work/library", physicalRoot: "/work/library-wt")]
                ),
                temporaryDirectory: makeTestDirectory()
            )
            let folder = try XCTUnwrap(prompt.privateFolder, label)
            XCTAssertEqual(prompt.workingFolder, worktree, label)
            XCTAssertEqual(prompt.additionalFolders, ["/work/library-wt", folder.path], label)

            let written = try FileManager.default.contentsOfDirectory(atPath: folder.path).map { folder.appendingPathComponent($0) }
            let contents = try written.map { try Data(contentsOf: $0) }
            XCTAssertEqual(Set(contents), [Data(fileMap.utf8), Data(diff.utf8)], label)
            for file in written {
                XCTAssertTrue(prompt.text.contains("- \(file.path)\n"), "\(label): \(file.path)")
            }
            for path in [folder.path] + written.map(\.path) {
                let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
                XCTAssertEqual(mode & 0o077, 0, "\(label): others can open \(path)")
            }
            XCTAssertEqual(prompt.text.contains("- \(worktree)/a.txt\n"), disabled.isEmpty, label)
            XCTAssertLessThanOrEqual(prompt.text.utf8.count, budget, label)

            prompt.removePrivateFolder()
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), label)
        }
    }

    func testAMessageOverTheLimitWhenShortenedIsRefusedWithoutLeavingAFolder() throws {
        let temporaryDirectory = try makeTestDirectory()

        XCTAssertThrowsError(try AntigravityOraclePrompt.make(
            for: message(
                files: [("\(worktree)/a.txt", "small file", nil)],
                fileTree: "map marker",
                question: String(repeating: "why ", count: budget / 4 + 1)
            ),
            temporaryDirectory: temporaryDirectory
        )) { error in
            guard case .invalidConfiguration? = error as? AIProviderError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path), [])
    }

    /// Packs `files` the way the app does, with the worktree as the project's first folder.
    private func message(
        files: [(physicalPath: String, content: String?, lineRanges: [LineRange]?)],
        fileTree: String = "",
        gitDiff: String? = nil,
        history: [ConversationEntry] = [],
        question: String = "Why does it fail?",
        disabledSections: Set<PromptSection> = [],
        otherRoots: [DomainMutationPhysicalRootMapping] = []
    ) -> AIMessage {
        let worktreeRootID = UUID()
        let entries = files.map { file in
            let rootID = file.physicalPath.hasPrefix(worktree + "/") ? worktreeRootID : UUID()
            let record = WorkspaceFileRecord(
                rootID: rootID,
                name: (file.physicalPath as NSString).lastPathComponent,
                relativePath: (file.physicalPath as NSString).lastPathComponent,
                fullPath: file.physicalPath,
                parentFolderID: nil
            )
            return ResolvedPromptFileEntry(
                file: record,
                lineRanges: file.lineRanges,
                mode: file.lineRanges == nil ? .fullFile : .sliced,
                loadedContent: file.content
            )
        }
        let fileContext = PromptPackagingService.packageFileContext(
            files: entries,
            fileTreeContent: fileTree,
            filePathDisplay: .full,
            codemapPresentation: .empty,
            displayPathResolver: { entry in
                entry.file.fullPath.replacingOccurrences(of: self.worktree, with: self.mainCheckout)
            }
        )
        return PromptPackagingService.buildAIMessage(
            systemPrompt: "Answer the question.",
            metaInstructions: [],
            fileTree: fileContext.fileTree,
            fileContents: fileContext.contentBlocks,
            gitDiff: gitDiff,
            conversation: history + [ConversationEntry(role: .user, content: question)],
            temperature: nil,
            promptSectionsOrder: PromptAssemblyBuilder.defaultSectionOrder,
            disabledPromptSections: disabledSections,
            projectAccess: OracleProjectAccess.make(
                mappings: [DomainMutationPhysicalRootMapping(canonicalRoot: mainCheckout, physicalRoot: worktree)] + otherRoots,
                contentRecords: fileContext.contentRecords
            )
        )
    }
}
