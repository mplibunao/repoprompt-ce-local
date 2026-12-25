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

    init(
        text: String,
        fontSize: CGFloat,
        forceTextColor: Color?,
        useMonospaced: Bool,
        bareURLLinkificationPolicy: BareURLLinkificationPolicy,
        suppressBareLinksTouchingEndBoundary: Bool = false
    ) {
        self.text = text
        self.fontSize = fontSize
        self.forceTextColor = forceTextColor
        self.useMonospaced = useMonospaced
        self.bareURLLinkificationPolicy = bareURLLinkificationPolicy
        self.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
    }

    func hasSameRenderingConfiguration(as other: Self) -> Bool {
        fontSize == other.fontSize &&
            forceTextColor == other.forceTextColor &&
            useMonospaced == other.useMonospaced &&
            bareURLLinkificationPolicy == other.bareURLLinkificationPolicy &&
            suppressBareLinksTouchingEndBoundary == other.suppressBareLinksTouchingEndBoundary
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
    let prefixCharacterCount: Int
    let prefixLineCount: Int
    let tailCharacterCount: Int
    let tailLineCount: Int
}

enum MarkdownStreamingFreezeBoundaryResolver {
    static let extremeCharacterThreshold = 20000
    static let extremeLineThreshold = 350
    static let minimumPrefixCharacterCount = 8000
    static let minimumTailCharacterCount = 4000
    static let minimumTailLineCount = 120
    static let preferredTailCharacterCount = 6000
    static let preferredTailLineCount = 140
    static let minimumFreezeAdvanceCharacterCount = 2500

    static func shouldConsiderSegmentation(for text: String) -> Bool {
        text.count >= extremeCharacterThreshold || lineCount(in: text) >= extremeLineThreshold
    }

    static func resolveBoundary(in text: String) -> MarkdownStreamingFreezeBoundary? {
        guard shouldConsiderSegmentation(for: text) else { return nil }
        let totalLineCount = lineCount(in: text)
        let candidates = blankLineBoundaryOffsets(in: text)
        guard !candidates.isEmpty else { return nil }

        let boundaries = candidates.compactMap { makeBoundary(in: text, utf16Offset: $0, totalLineCount: totalLineCount) }
        if let preferred = boundaries.reversed().first(where: {
            $0.tailCharacterCount >= preferredTailCharacterCount || $0.tailLineCount >= preferredTailLineCount
        }) {
            return preferred
        }
        return boundaries.last
    }

    static func split(text: String, atUTF16Offset utf16Offset: Int) -> (prefix: String, tail: String)? {
        guard utf16Offset > 0, utf16Offset < text.utf16.count else { return nil }
        let boundaryIndex = String.Index(utf16Offset: utf16Offset, in: text)
        return (
            prefix: String(text[..<boundaryIndex]),
            tail: String(text[boundaryIndex...])
        )
    }

    static func lineCount(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return text.reduce(into: 1) { count, character in
            if character == "\n" {
                count += 1
            }
        }
    }

    private static func blankLineBoundaryOffsets(in text: String) -> [Int] {
        let nsText = text as NSString
        let fullLength = nsText.length
        var searchLocation = 0
        var offsets: [Int] = []

        while searchLocation < fullLength {
            let searchRange = NSRange(location: searchLocation, length: fullLength - searchLocation)
            let range = nsText.range(of: "\n\n", options: [], range: searchRange)
            guard range.location != NSNotFound else { break }
            let boundaryOffset = range.location + range.length
            offsets.append(boundaryOffset)
            searchLocation = boundaryOffset
        }

        return offsets
    }

    private static func makeBoundary(
        in text: String,
        utf16Offset: Int,
        totalLineCount: Int
    ) -> MarkdownStreamingFreezeBoundary? {
        guard let split = split(text: text, atUTF16Offset: utf16Offset) else { return nil }
        let prefixCharacterCount = split.prefix.count
        let tailCharacterCount = split.tail.count
        guard prefixCharacterCount >= minimumPrefixCharacterCount,
              tailCharacterCount >= minimumTailCharacterCount
        else {
            return nil
        }

        let tailLineCount = lineCount(in: split.tail)
        guard tailLineCount >= minimumTailLineCount, !isFenceOpen(in: split.prefix), !startsInPipeTable(tail: split.tail, prefix: split.prefix) else { return nil }

        let prefixLineCount = max(0, totalLineCount - tailLineCount)
        return MarkdownStreamingFreezeBoundary(
            utf16Offset: utf16Offset,
            prefixCharacterCount: prefixCharacterCount,
            prefixLineCount: prefixLineCount,
            tailCharacterCount: tailCharacterCount,
            tailLineCount: tailLineCount
        )
    }

    private static func isFenceOpen(in text: String) -> Bool {
        var activeFenceMarker: String?
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            let trimmedLine = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard let marker = fenceMarker(in: trimmedLine) else { continue }
            if activeFenceMarker == marker {
                activeFenceMarker = nil
            } else if activeFenceMarker == nil {
                activeFenceMarker = marker
            }
        }
        return activeFenceMarker != nil
    }

    private static func fenceMarker(in line: String) -> String? {
        if line.hasPrefix("```") {
            return "```"
        }
        if line.hasPrefix("~~~") {
            return "~~~"
        }
        return nil
    }

    private static func startsInPipeTable(tail: String, prefix: String) -> Bool {
        guard let firstTailLine = firstNonEmptyLine(in: tail),
              looksLikePipeTableRow(firstTailLine),
              let lastPrefixLine = lastNonEmptyLine(in: prefix)
        else {
            return false
        }
        return looksLikePipeTableRow(lastPrefixLine) || looksLikePipeTableSeparator(lastPrefixLine)
    }

    private static func firstNonEmptyLine(in text: String) -> String? {
        text
            .split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty })
    }

    private static func lastNonEmptyLine(in text: String) -> String? {
        text
            .split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
            .reversed()
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty })
    }

    private static func looksLikePipeTableRow(_ line: String) -> Bool {
        line.hasPrefix("|") && line.contains("|")
    }

    private static func looksLikePipeTableSeparator(_ line: String) -> Bool {
        guard line.contains("-") else { return false }
        let stripped = line
            .replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty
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

    @State private var frozenBoundaryUTF16Offset: Int?

    var body: some View {
        Group {
            if let segments = textSegments {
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
        .onAppear {
            updateFrozenBoundary(using: initialBoundary)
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

    private var activeBoundaryOffset: Int {
        frozenBoundaryUTF16Offset ?? initialBoundary.utf16Offset
    }

    private var textSegments: (prefix: String, tail: String)? {
        MarkdownStreamingFreezeBoundaryResolver.split(text: text, atUTF16Offset: activeBoundaryOffset)
    }

    private func updateFrozenBoundary(using candidate: MarkdownStreamingFreezeBoundary?) {
        guard let candidate, frozenBoundaryUTF16Offset == nil else { return }
        frozenBoundaryUTF16Offset = candidate.utf16Offset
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
    private let allowsStreamingSegmentation: Bool
    /// Where to split a long streaming reply, or nil to render it whole. It decides both the renderer
    /// and whether the single renderer keeps its state. It is resolved with the view value because the
    /// search can take a second on a long reply, and publishing compiled text evaluates the body again.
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
                suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary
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
