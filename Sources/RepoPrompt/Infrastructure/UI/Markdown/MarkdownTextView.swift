import AppKit
import Combine
import Markdown
import SwiftUI

// MARK: - Markdown Text View

extension EnvironmentValues {
    /// Receives a value each time Markdown that a hidden window deferred has been compiled and installed
    /// after the window is shown. A container that keeps a scroll position learns of the new height here,
    /// because nothing else reports it. A subject is a reference, so passing it down doesn't invalidate
    /// the views that read it.
    @Entry var revealedMarkdownInstalls: PassthroughSubject<Void, Never>?
}

enum MarkdownRenderCadence: Equatable {
    case immediate
    case streamingCoalesced
}

struct MarkdownRenderSignature: Equatable {
    let text: String
    let fontSize: CGFloat
    let forceTextColor: Color?
    let useMonospaced: Bool
    let bareURLLinkificationPolicy: BareURLLinkificationPolicy
    let suppressBareLinksTouchingEndBoundary: Bool
    let preservesTrailingParagraphBreak: Bool

    init(
        text: String,
        fontSize: CGFloat,
        forceTextColor: Color?,
        useMonospaced: Bool,
        bareURLLinkificationPolicy: BareURLLinkificationPolicy,
        suppressBareLinksTouchingEndBoundary: Bool = false,
        preservesTrailingParagraphBreak: Bool = false
    ) {
        self.text = text
        self.fontSize = fontSize
        self.forceTextColor = forceTextColor
        self.useMonospaced = useMonospaced
        self.bareURLLinkificationPolicy = bareURLLinkificationPolicy
        self.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
        self.preservesTrailingParagraphBreak = preservesTrailingParagraphBreak
    }

    func hasSameRenderingConfiguration(as other: Self) -> Bool {
        fontSize == other.fontSize &&
            forceTextColor == other.forceTextColor &&
            useMonospaced == other.useMonospaced &&
            bareURLLinkificationPolicy == other.bareURLLinkificationPolicy &&
            suppressBareLinksTouchingEndBoundary == other.suppressBareLinksTouchingEndBoundary &&
            preservesTrailingParagraphBreak == other.preservesTrailingParagraphBreak
    }

    /// Compares bytes, because a combining mark at the start of an append changes the last character
    /// of the text before it.
    func isAppendOnlyRelative(to other: Self) -> Bool {
        hasSameRenderingConfiguration(as: other) &&
            text.utf8.starts(with: other.text.utf8)
    }
}

struct MarkdownStreamingAppendDelta: Equatable {
    let appendedCharacterCount: Int
    let appendedNewlineCount: Int

    static func between(previous: MarkdownRenderSignature, requested: MarkdownRenderSignature) -> Self? {
        guard requested.isAppendOnlyRelative(to: previous) else { return nil }
        let appendedText = String(requested.text.dropFirst(previous.text.count))
        return Self(
            appendedCharacterCount: appendedText.count,
            appendedNewlineCount: appendedText.reduce(into: 0) { count, character in
                if character == "\n" {
                    count += 1
                }
            }
        )
    }
}

enum MarkdownRenderSchedulingDecision: Equatable {
    case skip
    case compileNow
    case compileAfter(TimeInterval)
}

enum MarkdownStreamingCompileTier {
    case normal
    case large
    case extreme

    init(text: String) {
        switch text.count {
        case 20000...:
            self = .extreme
        case 8000...:
            self = .large
        default:
            self = .normal
        }
    }

    var minimumPublishInterval: TimeInterval {
        switch self {
        case .normal:
            0.20
        case .large:
            0.32
        case .extreme:
            0.50
        }
    }

    var quietWindow: TimeInterval {
        switch self {
        case .normal:
            0.12
        case .large:
            0.18
        case .extreme:
            0.25
        }
    }

    var minimumAppendedCharacterCount: Int {
        switch self {
        case .normal:
            0
        case .large:
            350
        case .extreme:
            700
        }
    }

    var minimumAppendedNewlineCount: Int {
        switch self {
        case .normal:
            0
        case .large:
            12
        case .extreme:
            24
        }
    }
}

enum MarkdownStreamingCompilePolicy {
    static func decision(
        cadence: MarkdownRenderCadence,
        hasCompiledText: Bool,
        lastPublishedSignature: MarkdownRenderSignature?,
        requestedSignature: MarkdownRenderSignature,
        lastPublishedAt: Date?,
        now: Date
    ) -> MarkdownRenderSchedulingDecision {
        if lastPublishedSignature == requestedSignature {
            return .skip
        }

        guard cadence == .streamingCoalesced, hasCompiledText, let lastPublishedSignature, let appendDelta = MarkdownStreamingAppendDelta.between(previous: lastPublishedSignature, requested: requestedSignature) else {
            return .compileNow
        }

        let tier = MarkdownStreamingCompileTier(text: requestedSignature.text)
        let elapsedSinceLastPublish = lastPublishedAt.map { now.timeIntervalSince($0) } ?? .infinity
        if elapsedSinceLastPublish < tier.minimumPublishInterval {
            return .compileAfter(max(tier.quietWindow, tier.minimumPublishInterval - elapsedSinceLastPublish))
        }

        guard tier.minimumAppendedCharacterCount > 0 || tier.minimumAppendedNewlineCount > 0 else {
            return .compileNow
        }

        if appendDelta.appendedCharacterCount < tier.minimumAppendedCharacterCount,
           appendDelta.appendedNewlineCount < tier.minimumAppendedNewlineCount
        {
            return .compileAfter(tier.quietWindow)
        }

        return .compileNow
    }
}

enum MarkdownStreamingSegmentationPolicy {
    static func shouldUseSegmentedRenderer(
        isMarkdown: Bool,
        allowsStreamingSegmentation: Bool,
        renderCadence: MarkdownRenderCadence,
        text: String
    ) -> Bool {
        guard isMarkdown,
              allowsStreamingSegmentation,
              renderCadence == .streamingCoalesced
        else {
            return false
        }
        return MarkdownStreamingFreezeBoundaryResolver.shouldConsiderSegmentation(for: text)
    }
}

struct MarkdownStreamingFreezeBoundary: Equatable {
    let utf16Offset: Int
}

enum MarkdownStreamingFreezeBoundaryResolver {
    static let extremeCharacterThreshold = 20000
    static let extremeLineThreshold = 350
    static let minimumPrefixUTF8Bytes = 8000
    static let minimumTailUTF8Bytes = 4000
    private static let validationWindowUTF8Bytes = 32768

    private struct BoundaryProbe {
        let source: String
        let lineStarts: [Int: Int]
        let blankLineEnds: [Int: Int]
    }

    static func shouldConsiderSegmentation(for text: String) -> Bool {
        if text.utf8.count >= extremeCharacterThreshold,
           hasAtLeastCharacters(extremeCharacterThreshold, in: text)
        {
            return true
        }
        return hasAtLeastLines(extremeLineThreshold, in: text)
    }

    static func resolveBoundary(in text: String) -> MarkdownStreamingFreezeBoundary? {
        guard shouldConsiderSegmentation(for: text) else { return nil }
        let utf8 = text.utf8
        let total = utf8.count

        // A link definition anywhere in the reply can resolve a reference on the other side of the split.
        guard total >= minimumPrefixUTF8Bytes + minimumTailUTF8Bytes,
              text.range(of: "]:", options: .literal) == nil,
              let probe = boundaryProbe(in: utf8, total: total)
        else {
            return nil
        }

        var lastValidUTF8Offset: Int?
        var previous: (any Markdown.Markup)?
        for child in Markdown.Document(parsing: probe.source).children {
            defer { previous = child }
            guard let previous,
                  let previousRange = previous.range,
                  let currentRange = child.range
            else {
                continue
            }

            let startLine = currentRange.lowerBound.line
            guard startLine > previousRange.upperBound.line + 1,
                  let offset = probe.blankLineEnds[startLine],
                  offset >= minimumPrefixUTF8Bytes,
                  total - offset >= minimumTailUTF8Bytes,
                  canSplit(
                      between: previous,
                      previousStartLine: previousRange.lowerBound.line,
                      and: child,
                      currentRange: currentRange,
                      offset: offset,
                      utf8: utf8,
                      probe: probe
                  )
            else {
                continue
            }

            lastValidUTF8Offset = offset
        }

        guard let utf8Offset = lastValidUTF8Offset else { return nil }
        let boundaryIndex = utf8.index(utf8.startIndex, offsetBy: utf8Offset)
        let utf16Offset = text.utf16.distance(from: text.utf16.startIndex, to: boundaryIndex)
        return MarkdownStreamingFreezeBoundary(utf16Offset: utf16Offset)
    }

    static func split(text: String, atUTF16Offset utf16Offset: Int) -> (prefix: String, tail: String)? {
        guard utf16Offset > 0, utf16Offset < text.utf16.count else { return nil }
        let boundaryIndex = String.Index(utf16Offset: utf16Offset, in: text)
        return (
            prefix: String(text[..<boundaryIndex]),
            tail: String(text[boundaryIndex...])
        )
    }

    /// Scans at most 32 KiB of complete lines so the CommonMark pass stays bounded even when no cut exists.
    private static func boundaryProbe(in utf8: String.UTF8View, total: Int) -> BoundaryProbe? {
        let byteCount = min(total, validationWindowUTF8Bytes)
        let startIndex = utf8.startIndex
        let endIndex = utf8.index(startIndex, offsetBy: byteCount)
        var offset = 0
        var line = 1
        var lastCompleteLineEnd = 0
        var isBlank = true
        var pendingCR = false
        var hasCandidate = false
        var lineStarts = [1: 0]
        var blankLineEnds: [Int: Int] = [:]

        for byte in utf8[startIndex ..< endIndex] {
            // A bare CR puts CommonMark line numbers out of sync with our LF offsets.
            if pendingCR, byte != 0x0A {
                return nil
            }
            offset += 1
            pendingCR = byte == 0x0D
            switch byte {
            case 0x0A:
                line += 1
                lastCompleteLineEnd = offset
                lineStarts[line] = offset
                if isBlank {
                    blankLineEnds[line] = offset
                    if offset >= minimumPrefixUTF8Bytes, total - offset >= minimumTailUTF8Bytes {
                        hasCandidate = true
                    }
                }
                isBlank = true
            case 0x09, 0x0D, 0x20:
                break
            default:
                isBlank = false
            }
        }

        guard hasCandidate else { return nil }
        let completeEndIndex = utf8.index(startIndex, offsetBy: lastCompleteLineEnd)
        return BoundaryProbe(
            source: String(decoding: utf8[startIndex ..< completeEndIndex], as: UTF8.self),
            lineStarts: lineStarts,
            blankLineEnds: blankLineEnds
        )
    }

    private static func canSplit(
        between previous: any Markdown.Markup,
        previousStartLine: Int,
        and current: any Markdown.Markup,
        currentRange: Markdown.SourceRange,
        offset: Int,
        utf8: String.UTF8View,
        probe: BoundaryProbe
    ) -> Bool {
        // Exclude cuts before tables (which drop their leading hasPredecessor newline) and before
        // code blocks (whose -6pt top background expansion clips at y=0).
        let currentStartLine = currentRange.lowerBound.line
        let currentEndLine = currentRange.upperBound.line
        let currentIsATXHeading = current is Markdown.Heading
            && currentStartLine == currentEndLine
            && isATXHeadingStart(in: utf8, at: offset)
        let currentIsHeading = current is Markdown.Heading
        let currentIsParagraph = current is Markdown.Paragraph
        let currentIsList = current is Markdown.UnorderedList || current is Markdown.OrderedList
        guard currentIsHeading || currentIsParagraph || currentIsList else {
            return false
        }

        // Exclude cuts after thematic breaks (extra trailing line fragment), quotes, HTML blocks,
        // and indented code blocks.
        let previousIsClosedFencedCode: Bool = if previous is Markdown.CodeBlock,
                                                  let startOffset = probe.lineStarts[previousStartLine]
        {
            isFencedCodeStart(in: utf8, at: startOffset)
        } else {
            false
        }
        let previousIsAlwaysComplete = previousIsClosedFencedCode
            || previous is Markdown.Heading
            || previous is Markdown.Table
        let previousIsParagraph = previous is Markdown.Paragraph
        let previousIsList = previous is Markdown.UnorderedList || previous is Markdown.OrderedList
        guard previousIsAlwaysComplete || previousIsParagraph || previousIsList else {
            return false
        }

        if previousIsList, currentIsList || startsWithIndent(in: utf8, at: offset) {
            return false
        }
        if currentIsATXHeading {
            return true
        }

        // Require a blank line after the second block when either side is a paragraph so an
        // unterminated trailing paragraph cannot turn into a Setext heading or table later.
        let hasFollowingBlankLine = probe.blankLineEnds[currentEndLine + 2] != nil
        if previousIsParagraph || currentIsParagraph {
            return hasFollowingBlankLine
        }
        if previousIsAlwaysComplete {
            return true
        }
        return hasFollowingBlankLine
    }

    private static func isFencedCodeStart(in utf8: String.UTF8View, at byteOffset: Int) -> Bool {
        var index = utf8.index(utf8.startIndex, offsetBy: byteOffset)
        var spaces = 0
        while index < utf8.endIndex, utf8[index] == 0x20, spaces < 3 {
            utf8.formIndex(after: &index)
            spaces += 1
        }
        guard index < utf8.endIndex else { return false }
        let marker = utf8[index]
        guard marker == 0x60 || marker == 0x7E else { return false }
        var run = 0
        while index < utf8.endIndex, utf8[index] == marker {
            run += 1
            if run == 3 {
                return true
            }
            utf8.formIndex(after: &index)
        }
        return false
    }

    private static func isATXHeadingStart(in utf8: String.UTF8View, at byteOffset: Int) -> Bool {
        var index = utf8.index(utf8.startIndex, offsetBy: byteOffset)
        var spaces = 0
        while index < utf8.endIndex, utf8[index] == 0x20, spaces < 3 {
            utf8.formIndex(after: &index)
            spaces += 1
        }
        return index < utf8.endIndex && utf8[index] == 0x23
    }

    private static func startsWithIndent(in utf8: String.UTF8View, at byteOffset: Int) -> Bool {
        let index = utf8.index(utf8.startIndex, offsetBy: byteOffset)
        guard index < utf8.endIndex else { return false }
        let byte = utf8[index]
        return byte == 0x20 || byte == 0x09
    }

    private static func hasAtLeastLines(_ threshold: Int, in text: String) -> Bool {
        guard !text.isEmpty else { return threshold <= 0 }
        var lines = 1
        if lines >= threshold {
            return true
        }
        for byte in text.utf8 where byte == 0x0A {
            lines += 1
            if lines >= threshold {
                return true
            }
        }
        return false
    }

    private static func hasAtLeastCharacters(_ threshold: Int, in text: String) -> Bool {
        var count = 0
        var index = text.startIndex
        while index < text.endIndex {
            count += 1
            if count >= threshold {
                return true
            }
            text.formIndex(after: &index)
        }
        return false
    }
}

private struct MarkdownRenderRequestContext: Equatable {
    let signature: MarkdownRenderSignature
    let cadence: MarkdownRenderCadence
}

private struct MarkdownRenderObservation: Equatable {
    let request: MarkdownRenderRequestContext
    let isPresentationVisible: Bool
}

private struct SegmentedStreamingMarkdownTextView: View, Equatable {
    let text: String
    let allowInteraction: Bool
    let forceTextColor: Color?
    let useMonospaced: Bool
    let bareURLLinkificationPolicy: BareURLLinkificationPolicy
    let suppressBareLinksTouchingEndBoundary: Bool
    let initialBoundary: MarkdownStreamingFreezeBoundary

    /// A replacement can leave the prefix intact but put a table or fence at the start of the tail.
    @State private var lastSplit: (text: String, boundary: MarkdownStreamingFreezeBoundary)

    init(
        text: String,
        allowInteraction: Bool,
        forceTextColor: Color?,
        useMonospaced: Bool,
        bareURLLinkificationPolicy: BareURLLinkificationPolicy,
        suppressBareLinksTouchingEndBoundary: Bool,
        initialBoundary: MarkdownStreamingFreezeBoundary
    ) {
        self.text = text
        self.allowInteraction = allowInteraction
        self.forceTextColor = forceTextColor
        self.useMonospaced = useMonospaced
        self.bareURLLinkificationPolicy = bareURLLinkificationPolicy
        self.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
        self.initialBoundary = initialBoundary
        _lastSplit = State(initialValue: (text, initialBoundary))
    }

    var body: some View {
        let isAppend = text.utf8.starts(with: lastSplit.text.utf8)
        let boundary = isAppend ? lastSplit.boundary : initialBoundary
        if let segments = MarkdownStreamingFreezeBoundaryResolver.split(text: text, atUTF16Offset: boundary.utf16Offset) {
            VStack(alignment: .leading, spacing: 0) {
                if !segments.prefix.isEmpty {
                    MarkdownTextView(
                        text: segments.prefix,
                        isMarkdown: true,
                        allowInteraction: allowInteraction,
                        forceTextColor: forceTextColor,
                        useMonospaced: useMonospaced,
                        bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                        suppressBareLinksTouchingEndBoundary: false,
                        preservesTrailingParagraphBreak: true,
                        renderCadence: .immediate,
                        allowsStreamingSegmentation: false
                    )
                }
                MarkdownTextView(
                    text: segments.tail,
                    isMarkdown: true,
                    allowInteraction: allowInteraction,
                    forceTextColor: forceTextColor,
                    useMonospaced: useMonospaced,
                    bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                    suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary,
                    renderCadence: .streamingCoalesced,
                    allowsStreamingSegmentation: false
                )
            }
            .onChange(of: text) { _, current in
                lastSplit = (current, boundary)
            }
        } else {
            MarkdownTextView(
                text: text,
                isMarkdown: true,
                allowInteraction: allowInteraction,
                forceTextColor: forceTextColor,
                useMonospaced: useMonospaced,
                bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary,
                renderCadence: .streamingCoalesced,
                allowsStreamingSegmentation: false
            )
        }
    }

    static func == (lhs: SegmentedStreamingMarkdownTextView, rhs: SegmentedStreamingMarkdownTextView) -> Bool {
        lhs.text == rhs.text &&
            lhs.allowInteraction == rhs.allowInteraction &&
            lhs.forceTextColor == rhs.forceTextColor &&
            lhs.useMonospaced == rhs.useMonospaced &&
            lhs.bareURLLinkificationPolicy == rhs.bareURLLinkificationPolicy &&
            lhs.suppressBareLinksTouchingEndBoundary == rhs.suppressBareLinksTouchingEndBoundary &&
            lhs.initialBoundary == rhs.initialBoundary
    }
}

/// Renders text content - either as Markdown or plain Text.
/// Uses EnhancedMarkdownCompiler to create NSAttributedString once, then displays via AttributedTextView.
/// Tables are compiled into NSTextTable-backed attributed text and render through the same non-scrolling text view path.
struct MarkdownTextView: View, Equatable {
    let text: String
    let isMarkdown: Bool
    let allowInteraction: Bool
    let forceTextColor: Color?
    let useMonospaced: Bool
    let bareURLLinkificationPolicy: BareURLLinkificationPolicy
    let suppressBareLinksTouchingEndBoundary: Bool
    let renderCadence: MarkdownRenderCadence
    private let preservesTrailingParagraphBreak: Bool
    private let allowsStreamingSegmentation: Bool
    /// Resolve once per view value so publishing compiled text can reevaluate the body
    /// without searching for a split again.
    private let segmentedBoundary: MarkdownStreamingFreezeBoundary?
    @Environment(\.windowIsPresentationVisible) private var windowIsPresentationVisible
    @Environment(\.revealedMarkdownInstalls) private var revealedMarkdownInstalls
    @Environment(\.markdownFileLinkOpener) private var markdownFileLinkOpener
    #if DEBUG
        @Environment(\.agentTranscriptProbeRowID) private var probeRowID
        @Environment(\.agentTranscriptProbeWindowID) private var probeWindowID
    #endif
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    @State private var attributedText: NSAttributedString?
    @State private var compileTask: Task<Void, Never>?
    @State private var latestRequestedSignature: MarkdownRenderSignature?
    @State private var lastPublishedSignature: MarkdownRenderSignature?
    @State private var lastPublishedAt: Date?
    @State private var latestRequestID: Int = 0
    /// Whether showing the window scheduled a compile that hasn't published yet.
    @State private var isRevealCompilePending = false
    @State private var publishedRevealCompileCount = 0
    /// Whether the segmented renderer took over since this view last published compiled text.
    @State private var wasSegmented = false

    #if DEBUG
        /// Lets a test count boundary searches.
        static var boundarySearchCount = 0
    #endif

    init(
        text: String,
        isMarkdown: Bool = true,
        allowInteraction: Bool = true,
        forceTextColor: Color? = nil,
        useMonospaced: Bool = false,
        bareURLLinkificationPolicy: BareURLLinkificationPolicy = .disabled,
        suppressBareLinksTouchingEndBoundary: Bool = false,
        preservesTrailingParagraphBreak: Bool = false,
        renderCadence: MarkdownRenderCadence = .immediate,
        allowsStreamingSegmentation: Bool = true
    ) {
        self.text = text
        self.isMarkdown = isMarkdown
        self.allowInteraction = allowInteraction
        self.forceTextColor = forceTextColor
        self.useMonospaced = useMonospaced
        self.bareURLLinkificationPolicy = bareURLLinkificationPolicy
        self.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
        self.preservesTrailingParagraphBreak = preservesTrailingParagraphBreak
        self.renderCadence = renderCadence
        self.allowsStreamingSegmentation = allowsStreamingSegmentation
        if MarkdownStreamingSegmentationPolicy.shouldUseSegmentedRenderer(
            isMarkdown: isMarkdown,
            allowsStreamingSegmentation: allowsStreamingSegmentation,
            renderCadence: renderCadence,
            text: text
        ) {
            #if DEBUG
                Self.boundarySearchCount += 1
            #endif
            segmentedBoundary = MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: text)
        } else {
            segmentedBoundary = nil
        }
    }

    static func == (lhs: MarkdownTextView, rhs: MarkdownTextView) -> Bool {
        lhs.text == rhs.text &&
            lhs.isMarkdown == rhs.isMarkdown &&
            lhs.allowInteraction == rhs.allowInteraction &&
            lhs.forceTextColor == rhs.forceTextColor &&
            lhs.useMonospaced == rhs.useMonospaced &&
            lhs.bareURLLinkificationPolicy == rhs.bareURLLinkificationPolicy &&
            lhs.suppressBareLinksTouchingEndBoundary == rhs.suppressBareLinksTouchingEndBoundary &&
            lhs.preservesTrailingParagraphBreak == rhs.preservesTrailingParagraphBreak &&
            lhs.renderCadence == rhs.renderCadence &&
            lhs.allowsStreamingSegmentation == rhs.allowsStreamingSegmentation &&
            lhs.fontScale.preset.scaleFactor == rhs.fontScale.preset.scaleFactor
    }

    var body: some View {
        if isMarkdown {
            markdownBody
                .onAppear {
                    updateMarkdownRenderingLifecycle()
                }
                // A hidden window compiles nothing and keeps the last compiled output. Hiding
                // cancels the pending compile here because the compile task holds this view's
                // value from when it was scheduled and can't see the change. Revealing schedules
                // the latest request under the usual cadence.
                //
                // Request and visibility share one observation so that a reveal is recorded before
                // anything compiles. SwiftUI doesn't order two change actions, so a request change
                // could otherwise publish inline first, and the reveal signal would be lost.
                .onChange(of: renderObservation) { previous, current in
                    let visibilityChanged = previous.isPresentationVisible != current.isPresentationVisible
                    if visibilityChanged {
                        isRevealCompilePending = current.isPresentationVisible
                    }
                    updateMarkdownRenderingLifecycle()
                    if visibilityChanged {
                        isRevealCompilePending = compileTask != nil
                    }
                }
                // Sent from a change handler instead of the compile, so that SwiftUI has applied the
                // published text by the time a receiver acts on it.
                .onChange(of: publishedRevealCompileCount) { _, _ in
                    revealedMarkdownInstalls?.send()
                }
                .onDisappear {
                    cancelPendingCompile()
                }
        } else {
            Text(text)
                .font(useMonospaced ? .system(size: CGFloat(fontPreset.rawValue), design: .monospaced) : fontPreset.font)
                .textSelection(.enabled)
                .allowsHitTesting(allowInteraction)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var markdownBody: some View {
        if let segmentedBoundary {
            SegmentedStreamingMarkdownTextView(
                text: text,
                allowInteraction: allowInteraction,
                forceTextColor: forceTextColor,
                useMonospaced: useMonospaced,
                bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary,
                initialBoundary: segmentedBoundary
            )
        } else {
            markdownContent
        }
    }

    private var markdownContent: some View {
        AttributedTextView(
            attributedString: displayAttributedString,
            isEditable: false,
            allowsTextSelection: allowInteraction,
            linkOpener: markdownFileLinkOpener
        )
    }

    private var renderRequestContext: MarkdownRenderRequestContext {
        MarkdownRenderRequestContext(
            signature: MarkdownRenderSignature(
                text: text,
                fontSize: CGFloat(fontPreset.rawValue),
                forceTextColor: forceTextColor,
                useMonospaced: useMonospaced,
                bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary,
                preservesTrailingParagraphBreak: preservesTrailingParagraphBreak
            ),
            cadence: renderCadence
        )
    }

    private var renderObservation: MarkdownRenderObservation {
        MarkdownRenderObservation(request: renderRequestContext, isPresentationVisible: windowIsPresentationVisible)
    }

    /// Whether a first compile runs inside the update that asks for it. Only the parts of a segmented
    /// reply turn segmentation off. They, and a view that returns from the segmented renderer, replace
    /// formatted text, so a queued compile would show the source text first. Every other view queues
    /// its first compile, because a transcript that mounted while hidden reveals all its rows at once.
    private var compilesFirstTextInline: Bool {
        !allowsStreamingSegmentation || wasSegmented
    }

    private var displayAttributedString: NSAttributedString {
        if let compiled = attributedText {
            return compiled
        }
        let font = useMonospaced ?
            NSFont.monospacedSystemFont(ofSize: CGFloat(fontPreset.rawValue), weight: .regular) :
            NSFont.systemFont(ofSize: CGFloat(fontPreset.rawValue))
        let color = forceTextColor.map { NSColor($0) } ?? NSColor.textColor
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color
        ])
    }

    private func updateMarkdownRenderingLifecycle(now: Date = Date()) {
        guard isMarkdown, windowIsPresentationVisible else {
            cancelPendingCompile()
            return
        }
        guard segmentedBoundary == nil else {
            clearSingleRendererRenderState()
            return
        }
        scheduleMarkdownCompile(for: renderRequestContext, now: now)
    }

    private func scheduleMarkdownCompile(for context: MarkdownRenderRequestContext, now: Date = Date()) {
        guard isMarkdown, windowIsPresentationVisible else {
            cancelPendingCompile()
            return
        }

        let decision = MarkdownStreamingCompilePolicy.decision(
            cadence: context.cadence,
            hasCompiledText: attributedText != nil,
            lastPublishedSignature: lastPublishedSignature,
            requestedSignature: context.signature,
            lastPublishedAt: lastPublishedAt,
            now: now
        )

        latestRequestedSignature = context.signature

        switch decision {
        case .skip:
            cancelPendingCompile()
            isRevealCompilePending = false
            return
        case .compileNow where compilesFirstTextInline && attributedText == nil:
            compileMarkdown(for: context.signature, requestID: beginCompileRequest())
        case .compileNow:
            enqueueCompile(for: context.signature, after: nil)
        case let .compileAfter(delay):
            enqueueCompile(for: context.signature, after: delay)
        }
    }

    private func beginCompileRequest() -> Int {
        cancelPendingCompile()
        latestRequestID += 1
        return latestRequestID
    }

    private func enqueueCompile(for signature: MarkdownRenderSignature, after delay: TimeInterval?) {
        let requestID = beginCompileRequest()

        compileTask = Task { @MainActor in
            if let delay {
                let nanoseconds = UInt64(max(delay, 0) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
            }

            guard !Task.isCancelled, latestRequestID == requestID, latestRequestedSignature == signature else { return }

            compileMarkdown(for: signature, requestID: requestID)
        }
    }

    private func cancelPendingCompile() {
        compileTask?.cancel()
        compileTask = nil
    }

    private func clearSingleRendererRenderState() {
        guard !wasSegmented
            || attributedText != nil
            || compileTask != nil
            || latestRequestedSignature != nil
            || lastPublishedSignature != nil
            || lastPublishedAt != nil
            || isRevealCompilePending
        else {
            return
        }
        cancelPendingCompile()
        attributedText = nil
        latestRequestedSignature = nil
        lastPublishedSignature = nil
        lastPublishedAt = nil
        isRevealCompilePending = false
        wasSegmented = true
    }

    private func compileMarkdown(for signature: MarkdownRenderSignature, requestID: Int) {
        #if DEBUG
            AgentTranscriptTailRenderProbe.record(
                .markdownCompile(probeRowID),
                counting: .markdownCompile,
                windowID: probeWindowID
            )
        #endif
        let document = Document(parsing: signature.text)
        var compiler = EnhancedMarkdownCompiler()
        compiler.fontSize = signature.fontSize
        compiler.forceTextColor = signature.forceTextColor
        compiler.useMonospaced = signature.useMonospaced
        compiler.bareURLLinkificationPolicy = signature.bareURLLinkificationPolicy
        compiler.suppressBareLinksTouchingEndBoundary = signature.suppressBareLinksTouchingEndBoundary
        compiler.preservesTrailingParagraphBreak = signature.preservesTrailingParagraphBreak
        var compiled = compiler.attributedString(from: document)
        if let forceTextColor = signature.forceTextColor {
            compiled = applyTextColor(
                compiled,
                color: forceTextColor,
                preserveLinkColor: true
            )
        }

        guard latestRequestID == requestID, latestRequestedSignature == signature, renderRequestContext.signature == signature else { return }

        attributedText = compiled
        lastPublishedSignature = signature
        lastPublishedAt = Date()
        compileTask = nil
        wasSegmented = false
        if isRevealCompilePending {
            isRevealCompilePending = false
            publishedRevealCompileCount += 1
        }
    }

    private func applyTextColor(
        _ attributedString: NSAttributedString,
        color: Color,
        preserveLinkColor: Bool
    ) -> NSAttributedString {
        let mutable = attributedString.mutableCopy() as! NSMutableAttributedString
        mutable.applyForegroundColor(NSColor(color), preservingLinkRanges: preserveLinkColor)
        return mutable
    }
}

// MARK: - Preview

#if DEBUG
    struct MarkdownTextView_Previews: PreviewProvider {
        static var previews: some View {
            VStack(alignment: .leading, spacing: 16) {
                MarkdownTextView(
                    text: "# Hello World\n\nThis is **bold** and *italic* text.\n\n```swift\nlet x = 42\n```",
                    isMarkdown: true
                )

                MarkdownTextView(
                    text: "Plain text without markdown rendering",
                    isMarkdown: false
                )
            }
            .padding()
            .frame(width: 400)
        }
    }
#endif
