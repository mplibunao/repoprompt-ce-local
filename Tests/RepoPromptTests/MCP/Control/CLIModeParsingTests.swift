import MCP
@testable import RepoPromptMCP
import XCTest

#if DEBUG
    final class CLIModeParsingTests: XCTestCase {
        func testSingleShotRetainsLastSharedSelectorValues() {
            let mode = parseCLIMode(arguments: [
                "rpce-cli",
                "--tab", "first-tab",
                "-t", "last-tab",
                "--context-id", "first-context",
                "--context-id", "last-context",
                "-c", "workspace_context"
            ])

            guard case let .interactive(options) = mode else {
                return XCTFail("Expected interactive mode for a single-shot tool call")
            }

            XCTAssertEqual(options.callTool, "workspace_context")
            XCTAssertEqual(options.tabID, "last-tab")
            XCTAssertEqual(options.contextID, "last-context")
        }

        func testPlainREPLRetainsBothSharedSelectors() {
            let mode = parseCLIMode(arguments: [
                "rpce-cli",
                "-i",
                "-t", "review-tab",
                "--context-id", "compose-context"
            ])

            guard case let .interactive(options) = mode else {
                return XCTFail("Expected interactive mode for the plain REPL")
            }

            XCTAssertNil(options.callTool)
            XCTAssertEqual(options.tabID, "review-tab")
            XCTAssertEqual(options.contextID, "compose-context")
        }

        func testExecModePrecedenceAndSelectorStateRemainUnchanged() {
            let mode = parseCLIMode(arguments: [
                "rpce-cli",
                "-c", "workspace_context",
                "-t", "review-tab",
                "--context-id", "compose-context",
                "-e", "tree"
            ])

            guard case let .exec(options) = mode else {
                return XCTFail("Expected exec mode to retain precedence over interactive flags")
            }

            XCTAssertEqual(options.commands, ["tree"])
            XCTAssertEqual(options.tabID, "review-tab")
            XCTAssertEqual(options.contextID, "compose-context")
        }

        func testChatCommandsSendOnlyWhatOracleSendAccepts() throws {
            func arguments(_ command: String) throws -> [String: Value]? {
                let parsed = try MCPCommandParser.parseCommand(command, ctx: CommandParseContext())
                guard case let .aliasCall(toolName: "oracle_send", args: args) = parsed else { return nil }
                return try MCPCommandParser.convertToMCPValues(args)
            }

            let calls: [(command: String, arguments: [String: Value])] = [
                ("chat Hello there --chat-id abc --model M", ["message": "Hello there", "new_chat": false, "mode": "chat", "chat_id": "abc", "model": "M"]),
                ("chat Hello --new --mode plan", ["message": "Hello", "new_chat": true, "mode": "plan"]),
                ("newchat Hello --chat-id abc", ["message": "Hello", "new_chat": true, "mode": "chat", "chat_id": "abc"]),
                ("newchat Hello -c abc", ["message": "Hello", "new_chat": true, "mode": "chat", "chat_id": "abc"]),
                ("review Hello --mode chat", ["message": "Hello", "new_chat": true, "mode": "review"]),
                ("review Hello -m M", ["message": "Hello", "new_chat": true, "mode": "review", "model": "M"]),
                ("plan Hello --continue", ["message": "Hello", "new_chat": false, "mode": "plan"]),
                ("plan Hello -c", ["message": "Hello", "new_chat": false, "mode": "plan"]),
                ("review Hello -c abc", ["message": "Hello", "new_chat": false, "mode": "review", "chat_id": "abc"]),
                ("plan Hello -c other --chat-id abc --new-chat=true", ["message": "Hello", "new_chat": true, "mode": "plan", "chat_id": "abc"]),
                ("newchat Hello --new_chat=false", ["message": "Hello", "new_chat": false, "mode": "chat"])
            ]
            for call in calls {
                XCTAssertEqual(try arguments(call.command), call.arguments, call.command)
            }

            let refusals: [(command: String, flag: String)] = [
                (#"chat Hello --name "My chat""#, "--name"),
                ("newchat Hello --chat-name=Title", "--chat-name"),
                ("plan Hello --chat_name Title", "--chat_name"),
                ("review Hello -n Title", "-n"),
                ("chat Hello --include-diffs", "--include-diffs"),
                ("newchat Hello --include_diffs=false", "--include_diffs"),
                ("plan Hello --no-diffs", "--no-diffs"),
                ("review Hello --no_diffs", "--no_diffs"),
                ("review --no-diffs Hello", "--no-diffs"),
                ("chat Hello --chat-id", "--chat-id"),
                ("plan Hello --chat-id=", "--chat-id"),
                ("newchat Hello --chat-id abc --chat_id", "--chat_id"),
                ("review Hello --model", "--model"),
                ("chat Hello -m", "-m"),
                ("newchat Hello --mode", "--mode"),
                ("chat Hello -c", "-c")
            ]
            for refusal in refusals {
                XCTAssertThrowsError(try arguments(refusal.command), refusal.command) { error in
                    let text = (error as? CommandParseError)?.description ?? ""
                    XCTAssertTrue(text.hasSuffix(" " + refusal.flag), "\(refusal.command): \(text)")
                }
            }
        }
    }
#endif
