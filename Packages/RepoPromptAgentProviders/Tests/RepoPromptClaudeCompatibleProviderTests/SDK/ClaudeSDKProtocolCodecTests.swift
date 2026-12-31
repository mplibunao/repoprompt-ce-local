import Foundation
@testable import RepoPromptClaudeCompatibleProvider
import XCTest

final class ClaudeSDKProtocolCodecTests: XCTestCase {
    func testProtocolCodecSmokeDecodesControlRepairsControlCharactersAndEncodesUserMessage() throws {
        let controlLine = Data(#"{"type":"control_request","request_id":"req-1","request":{"subtype":"permission","tool_name":"read_file","input":{"path":"Sources/App.swift"}}}"#.utf8)

        let controlMessage = try ClaudeSDKProtocolCodec.decodeLine(controlLine)

        guard case let .controlRequest(request) = controlMessage else {
            XCTFail("Expected control request")
            return
        }
        XCTAssertEqual(request.requestID, "req-1")
        XCTAssertEqual(request.subtype, "permission")
        XCTAssertEqual(request.request["tool_name"], .string("read_file"))
        XCTAssertEqual(request.request["input"]?.objectValue?["path"], .string("Sources/App.swift"))

        let rawControlCharacterLine = Data("{\"type\":\"assistant\",\"message\":{\"content\":\"hello\nworld\"}}".utf8)
        let streamMessage = try ClaudeSDKProtocolCodec.decodeLine(rawControlCharacterLine)
        guard case let .streamPayload(payload) = streamMessage else {
            XCTFail("Expected stream payload")
            return
        }
        XCTAssertEqual(payload["type"], .string("assistant"))
        XCTAssertEqual(payload["message"]?.objectValue?["content"], .string("hello\nworld"))

        let userData = try ClaudeSDKProtocolCodec.encodeUserMessage(text: "Continue", sessionID: "session-1")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: userData) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "user")
        XCTAssertEqual(object["session_id"] as? String, "session-1")
        XCTAssertTrue(object["parent_tool_use_id"] is NSNull)
        let message = try XCTUnwrap(object["message"] as? [String: Any])
        XCTAssertEqual(message["role"] as? String, "user")
        XCTAssertNil(object["uuid"], "A message sent without an input UUID keeps the unstamped wire shape")

        let inputID = UUID()
        let stampedData = try ClaudeSDKProtocolCodec.encodeUserMessage(text: "Continue", sessionID: "session-1", uuid: inputID)
        let stampedObject = try XCTUnwrap(JSONSerialization.jsonObject(with: stampedData) as? [String: Any])
        var unstampedObject = stampedObject
        XCTAssertEqual(unstampedObject.removeValue(forKey: "uuid") as? String, inputID.uuidString)
        XCTAssertEqual(NSDictionary(dictionary: unstampedObject), NSDictionary(dictionary: object))

        let directData = try ClaudeSDKProtocolCodec.encodeUserMessage(
            text: "Continue",
            sessionID: "session-1",
            uuid: inputID,
            delivery: .duringReply
        )
        var directObject = try XCTUnwrap(JSONSerialization.jsonObject(with: directData) as? [String: Any])
        XCTAssertEqual(directObject.removeValue(forKey: "priority") as? String, "next")
        XCTAssertEqual(
            NSDictionary(dictionary: directObject),
            NSDictionary(dictionary: stampedObject),
            "Delivery during a reply adds only a top-level priority, and a standard message has none"
        )
    }

    func testToolInputKeepsNumbersAndBooleansThroughBothConversions() throws {
        let line = Data(#"{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"example_tool","input":{"offset":0,"limit":1,"values":[true,false,1.5,1234567890123456.5,9007199254740993,1e17]}}}"#.utf8)

        guard case let .controlRequest(request) = try ClaudeSDKProtocolCodec.decodeLine(line) else {
            XCTFail("Expected control request")
            return
        }
        let input = try XCTUnwrap(request.request["input"])

        // Compare enum cases, because Foundation treats 1 and true as equal.
        XCTAssertEqual(input, .object([
            "offset": .integer(0),
            "limit": .integer(1),
            "values": .array([
                .bool(true),
                .bool(false),
                .double(1.5),
                .double(1_234_567_890_123_456.5),
                .integer(9_007_199_254_740_993),
                .integer(100_000_000_000_000_000)
            ])
        ]))
        XCTAssertEqual(
            try ClaudeProviderJSONValue(any: input.foundationObject()),
            input,
            "Bool, Int and Double from foundationObject() keep value and type through Swift's bridge, as in the app's reply"
        )
    }
}
