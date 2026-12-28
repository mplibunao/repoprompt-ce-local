@testable import RepoPromptApp
import XCTest

final class DiffChunkTextApplierTests: XCTestCase {
    func testAdjustsLaterStartLineForCumulativeOffsets() throws {
        let scenarios: [(name: String, chunks: [DiffChunk], expected: String)] = [
            (
                "insertion shifts later replacement forward",
                [
                    DiffChunk(
                        lines: [DiffLine(content: "+inserted")],
                        startLine: 2
                    ),
                    DiffChunk(
                        lines: [
                            DiffLine(content: "-d"),
                            DiffLine(content: "+D")
                        ],
                        startLine: 3
                    )
                ],
                "a\nb\ninserted\nc\nD"
            ),
            (
                "insertion keeps its line when a later replacement starts at the same original line",
                [
                    DiffChunk(
                        lines: [DiffLine(content: "+inserted")],
                        startLine: 2
                    ),
                    DiffChunk(
                        lines: [
                            DiffLine(content: "-c"),
                            DiffLine(content: "+C")
                        ],
                        startLine: 2
                    )
                ],
                "a\nb\ninserted\nC\nd"
            ),
            (
                "deletion shifts later replacement backward",
                [
                    DiffChunk(
                        lines: [DiffLine(content: "-b")],
                        startLine: 1
                    ),
                    DiffChunk(
                        lines: [
                            DiffLine(content: "-d"),
                            DiffLine(content: "+D")
                        ],
                        startLine: 3
                    )
                ],
                "a\nc\nD"
            )
        ]

        for scenario in scenarios {
            try XCTContext.runActivity(named: scenario.name) { _ in
                let result = try DiffChunkTextApplier.apply(chunks: scenario.chunks, to: "a\nb\nc\nd")
                XCTAssertEqual(result, scenario.expected)
            }
        }
    }

    func testPreservesTextShapeAndReturnsOriginalTextForEmptyChunks() throws {
        let replacementChunk = DiffChunk(
            lines: [
                DiffLine(content: "-two"),
                DiffLine(content: "+TWO")
            ],
            startLine: 1
        )
        let scenarios: [(name: String, original: String, chunks: [DiffChunk], expected: String, forbiddenFragment: String?)] = [
            ("CRLF remains CRLF", "one\r\ntwo\r\nthree", [replacementChunk], "one\r\nTWO\r\nthree", "one\nTWO"),
            ("existing trailing LF remains present", "one\ntwo\n", [replacementChunk], "one\nTWO\n", nil),
            ("empty chunk input returns byte-equivalent original text", "one\r\ntwo\r\n", [], "one\r\ntwo\r\n", nil)
        ]

        for scenario in scenarios {
            try XCTContext.runActivity(named: scenario.name) { _ in
                let result = try DiffChunkTextApplier.apply(chunks: scenario.chunks, to: scenario.original)
                XCTAssertEqual(result, scenario.expected)
                if let forbiddenFragment = scenario.forbiddenFragment {
                    XCTAssertFalse(result.contains(forbiddenFragment))
                }
            }
        }
    }

    func testEachLineKeepsItsOwnEnding() throws {
        func chunk(_ lines: [String], at startLine: Int) -> DiffChunk {
            DiffChunk(lines: lines.map { DiffLine(content: $0) }, startLine: startLine)
        }
        let scenarios: [(name: String, original: String, chunk: DiffChunk, expected: String)] = [
            ("a replaced line keeps its ending", "a\r\nb\nc\r\nd\n", chunk(["-b", "+B"], at: 1), "a\r\nB\nc\r\nd\n"),
            ("a final newline of the rarer kind stays", "a\r\nb\r\nc\n", chunk(["-a", "+A"], at: 0), "A\r\nb\r\nc\n"),
            ("a new line ends like the line above", "a\r\nb\nc\n", chunk(["+new"], at: 1), "a\r\nnew\r\nb\nc\n"),
            ("a new first line ends like the line below", "a\r\nb\nc\n", chunk(["+new"], at: 0), "new\r\na\r\nb\nc\n"),
            ("joined lines end like the last of them", "a\r\nb\nc\r\n", chunk(["-a", "-b", "+ab"], at: 0), "ab\nc\r\n"),
            ("a line added after an unterminated one stays unterminated", "a\r\nb", chunk(["+c"], at: 2), "a\r\nb\r\nc"),
            ("removing every line removes its newline", "a\n", chunk(["-a"], at: 0), ""),
            (
                "new lines keep the file's ending after its only line break is removed",
                "a\r\nb",
                chunk(["-a", " b", "+c", "+d"], at: 0),
                "b\r\nc\r\nd"
            )
        ]

        for scenario in scenarios {
            let result = try DiffChunkTextApplier.apply(chunks: [scenario.chunk], to: scenario.original)
            XCTAssertEqual(result, scenario.expected, scenario.name)
        }
    }

    func testAppliesChunksInInputOrder() throws {
        let original = "a\nb"
        let chunks = [
            DiffChunk(
                lines: [DiffLine(content: "+first")],
                startLine: 1
            ),
            DiffChunk(
                lines: [DiffLine(content: "+second")],
                startLine: 1
            )
        ]

        let result = try DiffChunkTextApplier.apply(chunks: chunks, to: original)

        XCTAssertEqual(result, "a\nsecond\nfirst\nb")
    }

    func testAppliesDecodedIndentation() throws {
        let original = "func f() {\n}"
        let chunks = [
            DiffChunk(
                lines: [DiffLine(content: "+<s4>let value = 1")],
                startLine: 1
            )
        ]

        let result = try DiffChunkTextApplier.apply(chunks: chunks, to: original)

        XCTAssertEqual(result, "func f() {\n    let value = 1\n}")
    }
}
