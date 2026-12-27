import Foundation

package enum DiffChunkTextApplier {
    package static func apply(chunks: [DiffChunk], to originalText: String) throws -> String {
        guard !chunks.isEmpty else {
            return originalText
        }

        let decodedChunks = chunks.map { $0.withDecodedIndentation() }
        var adjustedStartLines = decodedChunks.map(\.startLine)
        var (currentLines, usualEnding) = String.splitContentPreservingLineEndings(originalText)
        // The ending of each line in `currentLines`, empty for a new line and an unterminated last one.
        var endings = String.splitContentPreservingAllLineEndings(originalText).map(\.ending)
        let hadTrailingNewline = endings.last?.isEmpty == false

        for index in decodedChunks.indices {
            let appliedStartLine = adjustedStartLines[index]
            let chunk = decodedChunks[index]

            currentLines = try DiffApplicator.apply(chunk, to: currentLines, startingAt: appliedStartLine)
            endings = try DiffApplicator.apply(
                endingsChunk(for: chunk, endings: endings, startingAt: appliedStartLine),
                to: endings,
                startingAt: appliedStartLine
            )

            let difference = chunk.lineCountDifference()
            guard difference != 0 else { continue }

            // A pure insertion pushes the original line at its start down; a later chunk that consumes that line moves with it.
            for laterIndex in decodedChunks.index(after: index) ..< decodedChunks.endIndex
                where adjustedStartLines[laterIndex] > appliedStartLine
                || (
                    adjustedStartLines[laterIndex] == appliedStartLine
                        && chunk.oldLineCount == 0
                        && decodedChunks[laterIndex].oldLineCount > 0
                )
            {
                adjustedStartLines[laterIndex] = clamp(
                    adjustedStartLines[laterIndex] + difference,
                    to: 0 ... currentLines.count
                )
            }
        }

        // A line without an ending takes the one above it, or the one below at the top of the file. If the
        // chunks removed every ending, it takes the one that was most common in the file.
        var ending = endings.first { !$0.isEmpty } ?? usualEnding
        var text = ""
        for (index, line) in currentLines.enumerated() {
            if !endings[index].isEmpty { ending = endings[index] }
            text += line
            if hadTrailingNewline || index < currentLines.count - 1 { text += ending }
        }
        return text
    }

    /// `chunk` as an edit of the endings. In a run of changes, the added lines pair up with the removed ones
    /// from the end and get their endings, so joined lines end like the last of them. Extra added lines get
    /// the ending of the first removed line, or an empty one if the run removes nothing.
    private static func endingsChunk(for chunk: DiffChunk, endings: [String], startingAt startLine: Int) -> DiffChunk {
        var result = chunk
        var line = startLine
        var index = 0
        while index < chunk.lines.count {
            let run = chunk.lines[index...].prefix { $0.type != .context }
            let additions = run.indices.filter { run[$0].type == .addition }
            let replaced = endings.dropFirst(line).prefix(run.count - additions.count)
            for (offset, position) in additions.reversed().enumerated() {
                result.lines[position].content = replaced.dropLast(offset).last ?? replaced.first ?? ""
            }
            line += run.count - additions.count + 1
            index = run.endIndex + 1
        }
        return result
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
