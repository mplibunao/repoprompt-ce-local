import Foundation

/// Recognizes a reply that is only a request to run a tool. An Oracle has no tools, so such a reply
/// answers nothing.
enum ToolRequestReply {
    /// DeepSeek's markup as it arrives through OpenCode. The bars are U+FF5C.
    private static let opening = "<\u{FF5C}\u{FF5C}DSML\u{FF5C}\u{FF5C} calls>"
    private static let closing = "</\u{FF5C}\u{FF5C}DSML\u{FF5C}\u{FF5C} calls>"

    /// Any text beside the request can be an answer, so the first closing tag has to end the reply.
    static func isWholeReply(_ reply: String) -> Bool {
        var text = reply
        _ = ChatNameExtractor.extractAndRemove(from: &text)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix(opening) && text.range(of: closing)?.upperBound == text.endIndex
    }
}
