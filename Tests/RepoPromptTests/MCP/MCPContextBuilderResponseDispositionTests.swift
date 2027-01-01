@testable import RepoPromptApp
import XCTest

final class MCPContextBuilderResponseDispositionTests: XCTestCase {
    func testPlanOrQuestionIsNotSentWhenDiscoveryLeftTheSelectionEmpty() {
        for responseType in [ContextBuilderResponseType.plan, .question] {
            let empty = disposition(responseType, selection: StoredSelection())
            if case let .contextOnlyFailed(message) = empty {
                XCTAssertEqual(
                    message,
                    "context_builder_discovery_empty: Context Builder discovery finished with no files selected, "
                        + "so the \(responseType.rawValue) request was not sent."
                )
            } else {
                XCTFail("\(responseType) with an empty selection: expected contextOnlyFailed, got \(empty)")
            }

            let slicesOnly = disposition(
                responseType,
                selection: StoredSelection(slices: ["/repo/Sources/App.swift": [LineRange(start: 1, end: 20)]])
            )
            if case let .generate(_, prompt) = slicesOnly {
                XCTAssertEqual(prompt, "Explain the change")
            } else {
                XCTFail("\(responseType) with a sliced file: expected generate, got \(slicesOnly)")
            }
        }
    }

    /// A failed discovery and an empty selection end in a reply, not an error, and still count as the call's failure.
    func testFailuresThatEndInAReplyAreTheCallsFailure() {
        let empty = disposition(.plan, selection: StoredSelection())
        let cases: [(String, ContextBuilderRunTerminalOutcome, ContextBuilderResponseDisposition, String?)] = [
            ("failed discovery", .failed("Provider exited"), .contextOnly, "Provider exited"),
            (
                "empty selection",
                .completed,
                empty,
                "context_builder_discovery_empty: Context Builder discovery finished "
                    + "with no files selected, so the plan request was not sent."
            ),
            ("context only", .completed, .contextOnly, nil),
            ("cancelled", .cancelled, .contextOnly, nil)
        ]
        for (label, terminal, response, expected) in cases {
            XCTAssertEqual(
                MCPContextBuilderToolProvider.replyFailure(terminalDisposition: terminal, responseDisposition: response),
                expected,
                label
            )
        }
    }

    private func disposition(
        _ responseType: ContextBuilderResponseType,
        selection: StoredSelection
    ) -> ContextBuilderResponseDisposition {
        MCPContextBuilderToolProvider.responseDisposition(
            responseType: responseType,
            terminalDisposition: .completed,
            selection: selection,
            usedAgentOutputAsPrompt: false,
            effectivePrompt: "",
            callerInstructions: "Explain the change"
        )
    }
}
