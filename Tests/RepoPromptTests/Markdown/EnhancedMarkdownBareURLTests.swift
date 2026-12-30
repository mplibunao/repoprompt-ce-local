import AppKit
import Combine
import Markdown
@testable import RepoPromptApp
import SwiftUI
import XCTest

final class EnhancedMarkdownBareURLTests: XCTestCase {
    func testBareProseURLLinksOnlyWhenPolicyEnabled() {
        let disabled = compile("Visit https://example.com", policy: .disabled)
        XCTAssertTrue(linkedSubstrings(in: disabled).isEmpty)

        let enabled = compile("Visit https://example.com", policy: .httpHTTPSOnly)
        XCTAssertEqual(linkedSubstrings(in: enabled), ["https://example.com"])
    }

    func testExplicitMarkdownLinkStillWorksWhenBareURLPolicyDisabled() throws {
        let attributed = compile("Visit [the docs](https://example.com/docs)", policy: .disabled)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["the docs"])
        let rawRange = try XCTUnwrap(linkRanges(in: attributed).first)
        XCTAssertEqual(
            attributed.attribute(.markdownRawLink, at: rawRange.location, effectiveRange: nil) as? String,
            "https://example.com/docs"
        )
    }

    func testInlineCodeURLDoesNotBecomeBareLink() {
        let attributed = compile("Inline `https://code.example` then https://prose.example", policy: .httpHTTPSOnly)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://prose.example"])
    }

    func testFencedCodeBlockURLDoesNotBecomeBareLink() {
        let markdown = """
        ```
        curl https://code.example
        ```

        Prose https://prose.example
        """
        let attributed = compile(markdown, policy: .httpHTTPSOnly)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://prose.example"])
    }

    func testPreviewLikeMarkdownProtectsInlineAndFencedCodeURLs() {
        let markdown = """
        Inline `https://inline-code.example` stays code.

        ```bash
        curl https://fenced-code.example
        ```

        Prose https://prose.example.
        """
        let attributed = compile(markdown, policy: .httpHTTPSOnly, suppressBareLinksTouchingEndBoundary: true)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://prose.example"])
    }

    func testPreviewBoundarySuppressionRemovesBareURLAtDocumentEnd() {
        let completeBeforeBoundary = compile(
            "Prose https://example.com.",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        XCTAssertEqual(linkedSubstrings(in: completeBeforeBoundary), ["https://example.com"])

        let touchingBoundary = compile(
            "Prose https://example.com",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        XCTAssertTrue(linkedSubstrings(in: touchingBoundary).isEmpty)

        assertSuppressedBareURLIsNotVisuallyMarked(touchingBoundary, urlText: "https://example.com")
    }

    func testExplicitMarkdownLinkAtDocumentEndSurvivesBoundarySuppression() throws {
        let attributed = compile(
            "Visit [the docs](https://example.com/docs)",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["the docs"])
        XCTAssertEqual(
            attributed.attribute(.markdownRawLink, at: linkRange.location, effectiveRange: nil) as? String,
            "https://example.com/docs"
        )
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: linkRange.location, effectiveRange: nil))
    }

    func testExplicitMarkdownLinkWithURLLabelSurvivesBoundarySuppression() throws {
        let attributed = compile(
            "[https://example.com](https://example.com/docs)",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://example.com"])
        XCTAssertEqual(
            attributed.attribute(.markdownRawLink, at: linkRange.location, effectiveRange: nil) as? String,
            "https://example.com/docs"
        )
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: linkRange.location, effectiveRange: nil))
    }

    func testImageGeneratedLinkAtDocumentEndSurvivesBoundarySuppression() throws {
        let attributed = compile(
            "![Diagram](https://example.com/image.png)",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["Diagram (example.com)"])
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: linkRange.location, effectiveRange: nil))
    }

    func testSymbolGeneratedLinkDoesNotReceiveBareURLMarker() throws {
        let attributed = compile(
            "``https://example.com/symbol``",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true,
            options: .parseSymbolLinks
        )
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://example.com/symbol"])
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: linkRange.location, effectiveRange: nil))
    }

    @MainActor
    func testMarkdownWebLinkClickFallsThroughToAppKitDefaultOpening() throws {
        let attributed = compile("Visit https://example.com", policy: .httpHTTPSOnly)
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)
        let textView = NSTextView()
        textView.textStorage?.setAttributedString(attributed)
        let coordinator = MarkdownTextViewCoordinator()

        XCTAssertFalse(try coordinator.textView(textView, clickedOnLink: XCTUnwrap(URL(string: "https://example.com")), at: linkRange.location))
    }

    func testRenderSignatureConfigurationIncludesBareURLPolicy() {
        let disabled = MarkdownRenderSignature(
            text: "https://example.com",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .disabled
        )
        let enabled = MarkdownRenderSignature(
            text: "https://example.com",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )

        XCTAssertNotEqual(disabled, enabled)
        XCTAssertFalse(disabled.hasSameRenderingConfiguration(as: enabled))
        XCTAssertNil(MarkdownStreamingAppendDelta.between(previous: disabled, requested: enabled))
    }

    func testRenderSignatureConfigurationIncludesBoundarySuppression() {
        let ordinary = MarkdownRenderSignature(
            text: "https://example.com",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )
        let preview = MarkdownRenderSignature(
            text: "https://example.com",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )

        XCTAssertNotEqual(ordinary, preview)
        XCTAssertFalse(ordinary.hasSameRenderingConfiguration(as: preview))
        XCTAssertNil(MarkdownStreamingAppendDelta.between(previous: ordinary, requested: preview))
    }

    func testAppendThatCompletesACharacterWaitsForTheStreamingCadence() {
        func signature(_ text: String) -> MarkdownRenderSignature {
            MarkdownRenderSignature(text: text, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled)
        }
        let published = String(repeating: "plain words ", count: 2000) + "cafe"
        let now = Date(timeIntervalSinceReferenceDate: 0)
        func decision(for text: String) -> MarkdownRenderSchedulingDecision {
            MarkdownStreamingCompilePolicy.decision(
                cadence: .streamingCoalesced,
                hasCompiledText: true,
                lastPublishedSignature: signature(published),
                requestedSignature: signature(text),
                lastPublishedAt: now.addingTimeInterval(-0.075),
                now: now
            )
        }

        guard case .compileAfter = decision(for: published + "\u{0301} cafe") else {
            return XCTFail("An append that starts with a combining accent compiles at once")
        }
        XCTAssertEqual(decision(for: "P" + published.dropFirst()), .compileNow, "A changed earlier character is a replacement")
    }

    private func assertSuppressedBareURLIsNotVisuallyMarked(
        _ attributed: NSAttributedString,
        urlText: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let range = (attributed.string as NSString).range(of: urlText)
        XCTAssertNotEqual(range.location, NSNotFound, file: file, line: line)
        guard range.location != NSNotFound else { return }

        XCTAssertNil(attributed.attribute(.link, at: range.location, effectiveRange: nil), file: file, line: line)
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: range.location, effectiveRange: nil), file: file, line: line)
        XCTAssertNil(attributed.attribute(.underlineStyle, at: range.location, effectiveRange: nil), file: file, line: line)
        let foregroundColor = attributed.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        XCTAssertFalse(foregroundColor?.isEqual(NSColor.linkColor) ?? false, file: file, line: line)
    }

    private func compile(
        _ markdown: String,
        policy: BareURLLinkificationPolicy,
        suppressBareLinksTouchingEndBoundary: Bool = false,
        options: ParseOptions = []
    ) -> NSAttributedString {
        var compiler = EnhancedMarkdownCompiler()
        compiler.fontSize = 13
        compiler.bareURLLinkificationPolicy = policy
        compiler.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
        return compiler.attributedString(from: Document(parsing: markdown, options: options))
    }
}

@MainActor
final class MarkdownPresentationUpdateTests: XCTestCase {
    func testHiddenUpdatesKeepSelectionAndRevealOnlyLatestLargeMarkdown() {
        let source = String(
            repeating: "## Section\n\nA **bold** paragraph with a [link](https://example.com).\n\n```swift\nlet value = 42\n```\n\n",
            count: 1200
        )
        let initial = Self.compile(source)
        let textView = CodeBlockTextView()
        let coordinator = MarkdownTextViewCoordinator()
        func render(_ text: NSAttributedString, visible: Bool) {
            AttributedTextView(attributedString: text, isEditable: false, allowsTextSelection: true)
                .updateTextView(textView, coordinator: coordinator, presentationVisible: visible)
        }
        render(initial, visible: true)
        let selection = NSRange(location: 100, length: 500)
        textView.setSelectedRange(selection)
        let installed = NSAttributedString(attributedString: textView.attributedString())
        let initialVersion = textView.contentVersion

        for index in 0 ..< 20 {
            render(NSAttributedString(string: source + "Intermediate \(index)"), visible: false)
        }
        XCTAssertTrue(textView.attributedString().isEqual(to: installed))
        XCTAssertEqual(textView.selectedRange(), selection)
        XCTAssertEqual(textView.contentVersion, initialVersion)

        let latest = NSMutableAttributedString(attributedString: initial)
        latest.append(NSAttributedString(string: "Latest state"))
        render(latest, visible: true)
        XCTAssertEqual(textView.string, latest.string)
        XCTAssertEqual(textView.contentVersion, initialVersion + 1)
        XCTAssertEqual(textView.selectedRange(), selection)

        // The caller's own value again, not a copy of the installed storage, which AppKit has
        // already normalized.
        render(latest, visible: true)
        XCTAssertEqual(textView.contentVersion, initialVersion + 1, "Unchanged content must not replace text storage again")
    }

    func testHiddenEditableContentStillUpdates() {
        let textView = CodeBlockTextView()
        let coordinator = MarkdownTextViewCoordinator()
        let text = NSAttributedString(string: "Latest editable draft")
        AttributedTextView(attributedString: text, isEditable: true, allowsTextSelection: true)
            .updateTextView(textView, coordinator: coordinator, presentationVisible: false)
        XCTAssertEqual(textView.string, text.string)
        XCTAssertTrue(textView.isEditable)
        XCTAssertEqual(textView.contentVersion, 1)
    }

    func testInteractionFlagsAreRepairedAndDelegateRefreshDoesNotReplaceEqualContent() {
        let textView = CodeBlockTextView()
        let requested = Self.compile("""
        Prose with **bold**, `code`, and a [link](https://example.com).

        ```swift
        let value = 42
        let other = 7
        ```

        | Marker | Value |
        | --- | --- |
        | A | 1 |
        | B | 2 |

        - item one
        - item two
        """)
        let first = MarkdownTextViewCoordinator()
        AttributedTextView(attributedString: requested, isEditable: false, allowsTextSelection: true)
            .updateTextView(textView, coordinator: first, presentationVisible: true)
        let version = textView.contentVersion
        textView.isEditable = true
        textView.isSelectable = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.isGrammarCheckingEnabled = true
        textView.isAutomaticSpellingCorrectionEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = true
        textView.isAutomaticTextReplacementEnabled = true

        let next = MarkdownTextViewCoordinator()
        AttributedTextView(attributedString: requested, isEditable: false, allowsTextSelection: true)
            .updateTextView(textView, coordinator: next, presentationVisible: true)
        XCTAssertFalse(textView.isEditable)
        XCTAssertTrue(textView.isSelectable)
        XCTAssertFalse(textView.isContinuousSpellCheckingEnabled)
        XCTAssertFalse(textView.isGrammarCheckingEnabled)
        XCTAssertFalse(textView.isAutomaticSpellingCorrectionEnabled)
        XCTAssertFalse(textView.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(textView.isAutomaticTextReplacementEnabled)
        XCTAssertTrue(textView.delegate === next)
        XCTAssertEqual(textView.contentVersion, version, "Equal compiled content must not replace text storage")

        let restyled = NSMutableAttributedString(attributedString: requested)
        restyled.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 0, length: 5))
        for _ in 0 ..< 2 {
            AttributedTextView(attributedString: restyled, isEditable: false, allowsTextSelection: true)
                .updateTextView(textView, coordinator: next, presentationVisible: true)
        }
        XCTAssertEqual(
            textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
            NSColor.systemRed
        )
        XCTAssertEqual(textView.contentVersion, version + 1, "An attribute-only change replaces text storage once")
    }

    /// SwiftUI asks for the height at a new width before it changes the frame, for example when a scroller
    /// appears beside the chat. A height for the old width draws the next message over the last lines.
    func testHeightAtANewWidthDoesNotDependOnTheCurrentFrame() {
        let text = NSAttributedString(string: String(repeating: "These words wrap at every width. ", count: 40))
        for width: CGFloat in [320, 900] {
            let placed = Self.textView(showing: text)
            placed.setFrameSize(NSSize(width: 640, height: placed.measuredHeight(constrainedTo: 640)))
            XCTAssertEqual(
                placed.measuredHeight(constrainedTo: width),
                Self.textView(showing: text).measuredHeight(constrainedTo: width),
                "From 640 to \(width) pt"
            )
        }
    }

    func testFrozenBlockKeepsTheSameSpacingAsTheWholeReply() throws {
        func render(_ source: String, frozen: Bool = false) -> CodeBlockTextView {
            var compiler = EnhancedMarkdownCompiler()
            compiler.fontSize = 13
            compiler.hasStreamingTail = frozen
            return Self.textView(showing: compiler.attributedString(from: Document(parsing: source)))
        }

        // `growth` is how much taller the finished reply may be than its two parts.
        func check(
            _ name: String,
            _ block: String,
            then next: String = "Next paragraph.",
            growth: ClosedRange<CGFloat> = 0 ... 0
        ) throws {
            let prefix = block + "\n\n"
            let frozen = render(prefix, frozen: true)
            let tail = render(next)
            let whole = render(prefix + next)

            XCTAssertTrue(frozen.string + tail.string == whole.string, "Spacing after \(name)")
            for width: CGFloat in [640, 320] {
                // The tail's view starts where the frozen view ends.
                let tailTop = frozen.measuredHeight(constrainedTo: width)
                let wholeHeight = whole.measuredHeight(constrainedTo: width)
                let layoutManager = try XCTUnwrap(whole.layoutManager)
                let firstTailGlyph = layoutManager.glyphIndexForCharacter(at: (frozen.string as NSString).length)
                let expected = layoutManager.lineFragmentRect(forGlyphAt: firstTailGlyph, effectiveRange: nil).minY
                XCTAssertEqual(tailTop, expected, accuracy: 0.01, "First line after \(name) at \(width) pt")

                let grown = wholeHeight - tailTop - tail.measuredHeight(constrainedTo: width)
                XCTAssertTrue(growth.contains(grown), "\(name) at \(width) pt grows by \(grown) pt when it finishes")
            }
        }

        let table = "| A | B |\n| --- | --- |\n| x | y |"
        let list = "- First\n- Second"
        try check("paragraph", "First paragraph.")
        try check("wrapped paragraph", String(repeating: "The same words wrap at a narrower width. ", count: 2))
        try check("heading", "# Heading")
        try check("unordered list", list)
        try check("ordered list", "1. First\n2. Second")
        try check("fenced code", "~~~\nx\n~~~")
        try check("plain text table", table + String(repeating: "\n| x | y |", count: 301))
        try check("paragraph before a list", "First paragraph.", then: list)

        // The tail's view can't see a table above the split, so it keeps the smaller margin for plain text.
        try check("table", table, growth: 0 ... 3)
        try check("paragraph and table", "First paragraph.\n\n" + table, growth: 0 ... 3)

        // Both parts have the margin for a table, but the finished reply rounds its height only once.
        try check("tables on both sides", table, then: "Next paragraph.\n\n" + table, growth: -1.5 ... 1)
    }

    #if DEBUG
        func testHiddenCompileCancellationRevealsOnlyLatestSignature() async throws {
            var compiles = 0
            AgentTranscriptTailRenderProbe.sink = { event in
                if case .markdownCompile = event {
                    compiles += 1
                }
            }
            defer { AgentTranscriptTailRenderProbe.sink = nil }

            // Single renderer. The message is long enough that a small streamed append waits for
            // the coalescing quiet window, and short enough to stay out of segmented rendering.
            let base = Self.paragraphs(110)
            let pending = base + " pending"
            let latest = pending + ", then more, then the latest"
            XCTAssertEqual(MarkdownStreamingCompileTier(text: pending), .large)
            XCTAssertFalse(MarkdownStreamingFreezeBoundaryResolver.shouldConsiderSegmentation(for: latest))

            let single = MarkdownVisibilityHost(text: base)
            defer { single.close() }
            let firstOutput = Self.compile(base).string
            try await waitUntil(single, "first compile") { single.nativeStrings == [firstOutput] }
            XCTAssertEqual(compiles, 1)

            single.model.text = pending
            single.layout()
            single.model.isPresentationVisible = false
            single.layout()
            try await idle(single)
            XCTAssertEqual(compiles, 1, "Hiding cancels the compile the append scheduled")

            single.model.text = pending + ", then more"
            single.layout()
            single.model.useMonospaced = true
            single.layout()
            single.model.text = latest
            single.layout()
            try await idle(single)
            XCTAssertEqual(compiles, 1, "Nothing compiles while hidden")
            XCTAssertEqual(single.nativeStrings, [firstOutput], "The last compiled output stays installed")

            single.model.isPresentationVisible = true
            let latestOutput = Self.compile(latest, useMonospaced: true).string
            try await waitUntil(single, "reveal") {
                single.nativeStrings == [latestOutput] && single.firstFontIsFixedPitch
            }
            XCTAssertEqual(compiles, 2, "Reveal compiles only the latest request")
            try await idle(single)
            XCTAssertEqual(compiles, 2)
            XCTAssertEqual(single.nativeStrings, [latestOutput], "No earlier request lands after reveal")

            // Segmented rendering. The prefix and tail children each defer while hidden.
            let longBase = Self.paragraphs(300)
            let boundary = try XCTUnwrap(MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: longBase))
            func expectedOutputs(_ text: String) -> [String] {
                [Self.compile(boundary.prefix, frozen: true).string, Self.compile(boundary.tail(in: text)).string].sorted()
            }
            let segmented = MarkdownVisibilityHost(text: longBase)
            defer { segmented.close() }
            let mountedOutputs = expectedOutputs(longBase)
            try await waitUntil(segmented, "segmented first compile") { segmented.nativeStrings == mountedOutputs }

            segmented.model.isPresentationVisible = false
            segmented.layout()
            let compilesWhenHidden = compiles
            var segmentedLatest = longBase
            for index in 0 ..< 3 {
                segmentedLatest += "\n\nHidden paragraph \(index)."
                segmented.model.text = segmentedLatest
                segmented.layout()
            }
            try await idle(segmented)
            XCTAssertEqual(compiles, compilesWhenHidden, "No segmented child compiles while hidden")
            XCTAssertEqual(segmented.nativeStrings, mountedOutputs)

            segmented.model.isPresentationVisible = true
            let revealedOutputs = expectedOutputs(segmentedLatest)
            try await waitUntil(segmented, "segmented reveal") { segmented.nativeStrings == revealedOutputs }
        }

        func testStreamingMarkdownStaysFormattedWithoutFreezeBoundary() async throws {
            var compiledAt: [ContinuousClock.Instant] = []
            AgentTranscriptTailRenderProbe.sink = { event in
                if case .markdownCompile = event {
                    compiledAt.append(.now)
                }
            }
            defer { AgentTranscriptTailRenderProbe.sink = nil }

            // 349 lines in the large tier. The appended line crosses the line limit, and without a
            // blank line the resolver finds no boundary.
            let line = "- An item with **bold** text"
            let base = Array(repeating: line, count: 349).joined(separator: "\n")
            let crossing = base + "\n" + line
            let latest = crossing + " Final words."
            XCTAssertFalse(MarkdownStreamingFreezeBoundaryResolver.shouldConsiderSegmentation(for: base))
            XCTAssertTrue(MarkdownStreamingFreezeBoundaryResolver.shouldConsiderSegmentation(for: crossing))
            XCTAssertNil(MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: crossing))
            let baseOutput = Self.compile(base).string
            XCTAssertNotEqual(baseOutput, base)

            let host = MarkdownVisibilityHost(text: base)
            defer { host.close() }
            try await waitUntil(host, "first compile") { host.nativeStrings == [baseOutput] }
            compiledAt = []
            MarkdownTextView.boundarySearchCount = 0

            // Appending without suspending keeps the compile the appends schedule from running
            // before the checks.
            var lastAppendAt = ContinuousClock.now
            for text in [crossing, latest] {
                lastAppendAt = .now
                host.model.text = text
                host.layout()
                XCTAssertTrue(
                    host.nativeStrings == [baseOutput],
                    "The view shows \(host.nativeStrings == [text] ? "its source text" : "other text") instead of the compiled base"
                )
            }

            let latestOutput = Self.compile(latest).string
            try await waitUntil(host, "final compile") { host.nativeStrings != [baseOutput] }
            XCTAssertTrue(host.nativeStrings == [latestOutput], "The first output after the base isn't the compiled final text")
            XCTAssertEqual(compiledAt.count, 1)
            let quietWindow = MarkdownStreamingCompileTier(text: latest).quietWindow
            XCTAssertGreaterThanOrEqual(
                try XCTUnwrap(compiledAt.first) - lastAppendAt,
                .seconds(quietWindow),
                "The final compile ran before the quiet window ended"
            )
            XCTAssertEqual(MarkdownTextView.boundarySearchCount, 2, "Each append searches once, and publishing doesn't search again")
        }

        func testRendererSwitchesShowCompiledTextInTheSameLayout() async throws {
            let base = Self.paragraphs(110)
            let long = Self.paragraphs(300)
            let boundary = try XCTUnwrap(MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: long))
            let parts = (prefix: boundary.prefix, tail: boundary.tail(in: long))
            let host = MarkdownVisibilityHost(text: base)
            defer { host.close() }
            let baseOutput = Self.compile(base).string
            try await waitUntil(host, "first compile") { host.nativeStrings == [baseOutput] }

            // Only synchronous layouts from here, because a queued compile runs as soon as the test suspends.
            host.model.text = long
            host.layout()
            XCTAssertTrue(
                host.nativeStrings == [Self.compile(parts.prefix, frozen: true).string, Self.compile(parts.tail).string].sorted(),
                "Single to segmented: the view shows \(host.nativeStrings == [parts.prefix, parts.tail].sorted() ? "the parts' source text" : "other text")"
            )

            host.model.renderCadence = .immediate
            host.layout()
            XCTAssertTrue(
                host.nativeStrings == [Self.compile(long).string],
                "Segmented to single: the view shows \(host.nativeStrings == [long] ? "its source text" : "other text")"
            )
        }

        func testRevealAfterHiddenRendererSwitchShowsCompiledTextInTheSameLayout() async throws {
            var compiles = 0
            AgentTranscriptTailRenderProbe.sink = { event in
                if case .markdownCompile = event {
                    compiles += 1
                }
            }
            defer { AgentTranscriptTailRenderProbe.sink = nil }
            let base = Self.paragraphs(110)
            let long = Self.paragraphs(300)
            let boundary = try XCTUnwrap(MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: long))
            let parts = (prefix: boundary.prefix, tail: boundary.tail(in: long))
            let partOutputs = [Self.compile(parts.prefix, frozen: true).string, Self.compile(parts.tail).string].sorted()

            // The reply ends while the window is hidden, after the parts cleared the single renderer.
            let host = MarkdownVisibilityHost(text: long)
            defer { host.close() }
            try await waitUntil(host, "segmented first compile") { host.nativeStrings == partOutputs }
            var signals = 0
            let subscription = host.model.revealedMarkdownInstalls.sink { signals += 1 }
            defer { subscription.cancel() }
            host.model.isPresentationVisible = false
            host.layout()
            compiles = 0
            host.model.renderCadence = .immediate
            try await idle(host)
            XCTAssertEqual(compiles, 0, "Nothing compiles while hidden")

            // Only synchronous layouts until the assertion, because a queued compile runs as soon as
            // the test suspends.
            host.model.isPresentationVisible = true
            host.layout()
            XCTAssertTrue(
                host.nativeStrings == [Self.compile(long).string],
                "Reveal after the reply ended: the view shows \(host.nativeStrings == [long] ? "its source text" : "other text")"
            )
            try await idle(host)
            XCTAssertEqual(signals, 1, "The reveal signal is sent once")

            // Parts that first mount while the window is hidden.
            let partsHost = MarkdownVisibilityHost(text: base)
            defer { partsHost.close() }
            let baseOutput = Self.compile(base).string
            try await waitUntil(partsHost, "first compile") { partsHost.nativeStrings == [baseOutput] }
            partsHost.model.isPresentationVisible = false
            partsHost.layout()
            partsHost.model.text = long
            partsHost.layout()
            partsHost.model.isPresentationVisible = true
            partsHost.layout()
            XCTAssertTrue(
                partsHost.nativeStrings == partOutputs,
                "Reveal after the parts mounted: the view shows \(partsHost.nativeStrings == [parts.prefix, parts.tail].sorted() ? "the parts' source text" : "other text")"
            )
        }

        func testRevealQueuesFirstCompileOfARowMountedWhileHidden() async throws {
            var compiles = 0
            AgentTranscriptTailRenderProbe.sink = { event in
                if case .markdownCompile = event {
                    compiles += 1
                }
            }
            defer { AgentTranscriptTailRenderProbe.sink = nil }
            let text = Self.paragraphs(3)
            let host = MarkdownVisibilityHost(text: text, isPresentationVisible: false)
            defer { host.close() }

            host.model.isPresentationVisible = true
            host.layout()
            XCTAssertEqual(compiles, 0, "The update that shows the window doesn't wait for the row to compile")

            let output = Self.compile(text).string
            try await waitUntil(host, "queued first compile") { host.nativeStrings == [output] }
            XCTAssertEqual(compiles, 1)
        }

        func testFreezeBoundaryRespectsFenceRules() throws {
            let longLine = String(repeating: "a", count: 60)
            let filler200 = Array(repeating: longLine, count: 200).joined(separator: "\n")
            let filler150 = Array(repeating: longLine, count: 150).joined(separator: "\n")
            let laterParagraphs = (0 ..< 80)
                .map { "Later paragraph \($0) with **bold** text and `code` after the block." }
                .joined(separator: "\n\n")

            struct FenceCase {
                let name: String
                let text: String
                let expectedSplitAfter: String?
            }

            let cases: [FenceCase] = [
                FenceCase(
                    name: "three backticks inside open four-backtick block",
                    text: "````\n" + filler200 + "\n```\n\n" + filler150,
                    expectedSplitAfter: nil
                ),
                FenceCase(
                    name: "closed four-backtick block followed by paragraphs",
                    text: "````\n" + filler200 + "\n```\n\n" + filler150 + "\n````\n\n" + laterParagraphs,
                    expectedSplitAfter: "\n````\n\n"
                ),
                FenceCase(
                    name: "backticks inside open three-tilde block",
                    text: "~~~\n" + filler200 + "\n```\n\n" + filler150,
                    expectedSplitAfter: nil
                ),
                FenceCase(
                    name: "three tildes inside open four-tilde block",
                    text: "~~~~\n" + filler200 + "\n~~~\n\n" + filler150,
                    expectedSplitAfter: nil
                ),
                FenceCase(
                    name: "closed three-tilde block followed by paragraphs",
                    text: "~~~\n" + filler200 + "\n```\n\n" + filler150 + "\n~~~\n\n" + laterParagraphs,
                    expectedSplitAfter: "\n~~~\n\n"
                ),
                FenceCase(
                    name: "three-space indented open fence",
                    text: "   ```\n" + filler200 + "\n\n" + filler150,
                    expectedSplitAfter: nil
                ),
                FenceCase(
                    name: "four-space indented backticks do not open a fence",
                    text: "    ```\n\n" + Self.paragraphs(250),
                    expectedSplitAfter: "    ```\n\n"
                )
            ]

            for testCase in cases {
                let boundary = MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: testCase.text)
                if let marker = testCase.expectedSplitAfter {
                    let resolved = try XCTUnwrap(boundary, "\(testCase.name): expected a split boundary")
                    let markerRange = try XCTUnwrap(testCase.text.range(of: marker))
                    let minOffset = testCase.text.utf16.distance(from: testCase.text.startIndex, to: markerRange.upperBound)
                    XCTAssertGreaterThanOrEqual(
                        resolved.utf16Offset,
                        minOffset,
                        "\(testCase.name): split must fall at or after the closing fence"
                    )
                } else {
                    XCTAssertNil(boundary, "\(testCase.name): open fence must not split")
                }
            }
        }

        func testFreezeBoundaryRespectsBlockBoundariesAndSpacing() throws {
            // Loose list with blank lines must stay whole.
            let looseList = (0 ..< 300)
                .map { "- List item \($0) with enough prose to cross the streaming limit cleanly." }
                .joined(separator: "\n\n")
            XCTAssertNil(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: looseList),
                "Blank lines inside a loose list must not split"
            )

            // Indented block directly after a list must not split at that blank line.
            let tightList = (0 ..< 220)
                .map { "- Tight list item \($0) padding the list past the prefix threshold." }
                .joined(separator: "\n")
            let growingLines = Array(repeating: String(repeating: "g", count: 55), count: 130).joined(separator: "\n")
            let listThenIndented = tightList + "\n\n Indented paragraph directly after list.\n\n" + growingLines
            XCTAssertNil(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: listThenIndented),
                "Must not split directly after a list when the next block is indented"
            )

            // Growing last paragraph (no blank line after it) must not split before it.
            let longParagraph = Array(repeating: String(repeating: "p", count: 60), count: 230).joined(separator: "\n")
            let growingTailParagraph = longParagraph + "\n\n" + growingLines
            XCTAssertNil(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: growingTailParagraph),
                "Must not split before an unterminated trailing paragraph"
            )

            // Before a non-indented ATX heading splits even without a trailing blank line after the heading.
            let headingMarker = "## Next Section\n"
            let beforeATXHeading = longParagraph + "\n\n" + headingMarker + growingLines
            let headingBoundary = try XCTUnwrap(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: beforeATXHeading),
                "Should split before an ATX heading"
            )
            let expectedHeadingOffset = try XCTUnwrap(beforeATXHeading.range(of: headingMarker)).lowerBound
            XCTAssertEqual(
                headingBoundary.utf16Offset,
                beforeATXHeading.utf16.distance(from: beforeATXHeading.startIndex, to: expectedHeadingOffset)
            )

            // Never split directly before a pipe table or code block (spacing and top-border clipping).
            let pipeTable = "| Col A | Col B |\n| --- | --- |\n" +
                Array(repeating: "| alpha value | beta value |", count: 300).joined(separator: "\n")
            XCTAssertNil(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: longParagraph + "\n\n" + pipeTable),
                "Must not split directly before a table"
            )
            let codeBlock = "```swift\n" + Array(repeating: "let item = computeValue(42)", count: 320).joined(separator: "\n") + "\n```"
            XCTAssertNil(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: longParagraph + "\n\n" + codeBlock),
                "Must not split directly before a code block"
            )

            // Splits after a table or closed fenced code block followed by a blank line.
            let afterTableMarker = "## After Table\n"
            let afterTable = pipeTable + "\n\n" + afterTableMarker + growingLines
            let tableBoundary = try XCTUnwrap(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: afterTable),
                "Should split after a table followed by a blank line"
            )
            let expectedTableOffset = try XCTUnwrap(afterTable.range(of: afterTableMarker)).lowerBound
            XCTAssertEqual(
                tableBoundary.utf16Offset,
                afterTable.utf16.distance(from: afterTable.startIndex, to: expectedTableOffset)
            )

            let afterCodeMarker = "## After Code\n"
            let afterCode = codeBlock + "\n\n" + afterCodeMarker + growingLines
            let codeBoundary = try XCTUnwrap(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: afterCode),
                "Should split after a closed fenced code block"
            )
            let expectedCodeOffset = try XCTUnwrap(afterCode.range(of: afterCodeMarker)).lowerBound
            XCTAssertEqual(
                codeBoundary.utf16Offset,
                afterCode.utf16.distance(from: afterCode.startIndex, to: expectedCodeOffset)
            )

            // Never split directly before or after a thematic break (extra +19pt gap).
            let afterHR = codeBlock + "\n\n---\n\n## After HR\n" + growingLines
            XCTAssertNil(
                MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: afterHR),
                "Must not split directly before or after a thematic break"
            )
        }

        func testFreezeBoundaryRequiresIndependentBlocksWithinTheWindow() {
            let lead = String(repeating: "a", count: 9000)
            let tail = String(repeating: "b", count: 12000)
            let longBlock = String(repeating: "A line of a long block.\n", count: 1500)
            let paragraphs = Self.paragraphs(450)
            let definition = "[id]: https://example.com"
            let cases: [(String, String, Int?)] = [
                ("block quote", lead + "\n\n> quoted\n\n" + tail, nil),
                ("setext heading", lead + "\n\nHeading\n===\n\n\n" + tail, lead.utf16.count + 2),
                ("CRLF", lead + "\r\n\r\n# Next\r\n" + tail, lead.utf16.count + 4),
                ("byte order mark before a literal fence", lead + "\n\n\u{FEFF}~~~swift\n\n" + tail, nil),
                ("bare CR", lead + "\n\n# Next\ntext\r" + tail, nil),
                ("definition first", definition + "\n\n" + paragraphs + "\n\n[text][id]", nil),
                ("definition past the window", "[text][id]\n\n" + paragraphs + "\n\n" + definition, nil),
                ("long first block", "```\n" + longBlock + "```\n\n" + paragraphs, nil),
                ("long second paragraph", lead + "\n\n" + longBlock + "\n" + paragraphs, nil)
            ]

            for (name, text, offset) in cases {
                let boundary = MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: text)
                XCTAssertEqual(boundary?.utf16Offset, offset, name)
            }
        }

        func testReplacingStreamingTextResetsTheSplitAndKeepsItAsTheReplyGrows() async throws {
            let first = String(repeating: "a", count: 9000) + "\n\n"
            let replacement = String(repeating: "a", count: 12000) + "\n\n"
            let tail = "## Next\n" + String(repeating: "b", count: 12000)
            let growth = "\n\n## Later\n" + String(repeating: "c", count: 5000)
            let host = MarkdownVisibilityHost(text: first + tail)
            defer { host.close() }

            let renderedTail = Self.compile(tail).string
            let initial = [Self.compile(first, frozen: true).string, renderedTail].sorted()
            try await waitUntil(host, "first split") { host.nativeStrings == initial }

            host.model.text = replacement + tail
            let prefix = Self.compile(replacement, frozen: true).string
            let replaced = [prefix, renderedTail].sorted()
            try await waitUntil(host, "replacement prefix") { host.nativeStrings != initial }
            guard host.nativeStrings == replaced else {
                return XCTFail("The old split cuts the replacement paragraph in two")
            }

            let withFence = replacement + "~~~\nx\n~~~\n\n"
            host.model.text = withFence + tail
            let afterFence = Self.compile(withFence, frozen: true).string
            try await waitUntil(host, "replacement fence") { host.nativeStrings != replaced }
            guard host.nativeStrings == [afterFence, renderedTail].sorted() else {
                return XCTFail("The split must move past the fence")
            }

            XCTAssertTrue(afterFence + renderedTail == Self.compile(withFence + tail).string, "Spacing after the inserted fence")

            let searches = MarkdownTextView.boundarySearchCount
            host.model.text += growth
            let grown = [afterFence, Self.compile(tail + growth).string].sorted()
            try await waitUntil(host, "visible growth after replacement") { host.nativeStrings == grown }
            XCTAssertEqual(MarkdownTextView.boundarySearchCount, searches, "Appending to a valid split must not search again")

            host.model.text += "\n\n[id]: https://example.com"
            let whole = Self.compile(host.model.text).string
            try await waitUntil(host, "late link definition") { host.nativeStrings == [whole] }
        }

        func testFreezeBoundaryStopsAtTheLastCompleteLineInTheFirst32KiB() throws {
            // The heading ends at byte 32,766. The next character crosses the window edge.
            let prefix = String(repeating: "🌊", count: 8190) + "\n\n"
            let text = prefix + "# A\n🌊\n\n" + Self.paragraphs(180)

            let boundary = try XCTUnwrap(MarkdownStreamingFreezeBoundaryResolver.resolveBoundary(in: text))

            XCTAssertEqual(boundary.utf16Offset, prefix.utf16.count)
        }

        func testRevealSkippedWhenTextRevertsToPublishedDoesNotEmitLaterRevealSignal() async throws {
            let base = Self.paragraphs(3)
            let hiddenAppend = base + " extra"
            let laterVisibleEdit = base + " later"
            let revealedEdit = laterVisibleEdit + " revealed"

            let host = MarkdownVisibilityHost(text: base)
            defer { host.close() }
            let baseOutput = Self.compile(base).string
            try await waitUntil(host, "initial compile") { host.nativeStrings == [baseOutput] }

            var signals = 0
            let subscription = host.model.revealedMarkdownInstalls.sink { signals += 1 }
            defer { subscription.cancel() }

            host.model.isPresentationVisible = false
            host.layout()
            host.model.text = hiddenAppend
            host.layout()
            host.model.isPresentationVisible = true
            host.layout()
            host.model.text = base
            host.layout()
            try await idle(host)
            XCTAssertEqual(signals, 0, "Reverting to the already-displayed text must not emit a reveal signal")

            host.model.text = laterVisibleEdit
            let laterOutput = Self.compile(laterVisibleEdit).string
            try await waitUntil(host, "later visible compile") { host.nativeStrings == [laterOutput] }
            try await idle(host)
            XCTAssertEqual(signals, 0, "An ordinary edit after a skipped reveal must not emit a reveal signal")

            host.model.isPresentationVisible = false
            host.layout()
            host.model.text = revealedEdit
            host.layout()
            host.model.isPresentationVisible = true
            let revealedOutput = Self.compile(revealedEdit).string
            try await waitUntil(host, "completed reveal compile") { host.nativeStrings == [revealedOutput] }
            try await idle(host)
            XCTAssertEqual(signals, 1, "A reveal compile that publishes emits one reveal signal")
        }

        /// Lays out the host and services the main actor until `condition` holds.
        private func waitUntil(
            _ host: MarkdownVisibilityHost,
            _ label: String,
            until condition: () -> Bool
        ) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                host.layout()
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw MarkdownVisibilityWaitTimeout(label: label)
        }

        /// Lays out the host and services the main actor for longer than the slowest coalescing
        /// delay (0.5 seconds), so a compile that was wrongly left scheduled has run by the time
        /// the caller asserts that none did.
        private func idle(_ host: MarkdownVisibilityHost) async throws {
            let end = ContinuousClock.now + .milliseconds(700)
            while ContinuousClock.now < end {
                host.layout()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        private static func paragraphs(_ count: Int) -> String {
            (0 ..< count)
                .map { "Paragraph \($0) has **bold** text and `inline code`, padding the message to length." }
                .joined(separator: "\n\n")
        }
    #endif

    private static func textView(showing text: NSAttributedString) -> CodeBlockTextView {
        let view = CodeBlockTextView()
        view.textContainerInset = .zero
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.lineFragmentPadding = 0
        AttributedTextView(attributedString: text, isEditable: false, allowsTextSelection: true)
            .updateTextView(view, coordinator: MarkdownTextViewCoordinator(), presentationVisible: true)
        return view
    }

    private static func compile(_ markdown: String, useMonospaced: Bool = false, frozen: Bool = false) -> NSAttributedString {
        var compiler = EnhancedMarkdownCompiler()
        compiler.useMonospaced = useMonospaced
        compiler.hasStreamingTail = frozen
        return compiler.attributedString(from: Document(parsing: markdown))
    }
}

#if DEBUG
    private struct MarkdownVisibilityWaitTimeout: Error, CustomStringConvertible {
        let label: String
        var description: String {
            "Timed out waiting for \(label)"
        }
    }

    @MainActor
    private final class MarkdownVisibilityHostModel: ObservableObject {
        @Published var text: String
        @Published var useMonospaced = false
        @Published var renderCadence = MarkdownRenderCadence.streamingCoalesced
        @Published var isPresentationVisible: Bool
        let revealedMarkdownInstalls = PassthroughSubject<Void, Never>()

        init(text: String, isPresentationVisible: Bool) {
            self.text = text
            self.isPresentationVisible = isPresentationVisible
        }
    }

    private struct MarkdownVisibilityHostView: View {
        @ObservedObject var model: MarkdownVisibilityHostModel

        var body: some View {
            MarkdownTextView(text: model.text, useMonospaced: model.useMonospaced, renderCadence: model.renderCadence)
                .environment(\.windowIsPresentationVisible, model.isPresentationVisible)
                .environment(\.revealedMarkdownInstalls, model.revealedMarkdownInstalls)
                .frame(width: 640, alignment: .topLeading)
        }
    }

    /// A `MarkdownTextView` in a window that is never ordered on screen. The test drives
    /// presentation visibility through the environment value directly.
    @MainActor
    private struct MarkdownVisibilityHost {
        let model: MarkdownVisibilityHostModel
        let window: NSWindow
        let hostingView: NSHostingView<MarkdownVisibilityHostView>

        init(text: String, isPresentationVisible: Bool = true) {
            model = MarkdownVisibilityHostModel(text: text, isPresentationVisible: isPresentationVisible)
            hostingView = NSHostingView(rootView: MarkdownVisibilityHostView(model: model))
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 700, height: 800),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = hostingView
            hostingView.layoutSubtreeIfNeeded()
        }

        var nativeStrings: [String] {
            Self.nativeTextViews(in: hostingView).map(\.string).sorted()
        }

        var firstFontIsFixedPitch: Bool {
            guard let storage = Self.nativeTextViews(in: hostingView).first?.textStorage, storage.length > 0 else {
                return false
            }
            return (storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.isFixedPitch == true
        }

        func layout() {
            hostingView.layoutSubtreeIfNeeded()
        }

        func close() {
            window.contentView = nil
            window.close()
        }

        private static func nativeTextViews(in view: NSView) -> [CodeBlockTextView] {
            if let textView = view as? CodeBlockTextView {
                return [textView]
            }
            return view.subviews.flatMap { nativeTextViews(in: $0) }
        }
    }
#endif
