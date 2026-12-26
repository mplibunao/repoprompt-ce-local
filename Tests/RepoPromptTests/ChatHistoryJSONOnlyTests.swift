@testable import RepoPromptApp
@_spi(TestSupport) import RepoPromptShared
import XCTest

final class ChatHistoryJSONOnlyTests: XCTestCase {
    private var profileRoot: URL!
    private var realProfileRoot: URL!

    override func setUpWithError() throws {
        realProfileRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RepoPrompt CE", isDirectory: true)
        profileRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChatHistoryJSONOnlyTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("RepoPrompt CE", isDirectory: true)
        MCPFilesystemIdentity.test_setApplicationSupportRootOverride(profileRoot)
    }

    override func tearDownWithError() throws {
        MCPFilesystemIdentity.test_setApplicationSupportRootOverride(nil)
        if let profileRoot {
            try? FileManager.default.removeItem(at: profileRoot.deletingLastPathComponent())
        }
    }

    func testCurrentChatSessionSaveLoadUsesCEWorkspaceRoot() async throws {
        let message = StoredMessage(
            isUser: false,
            rawText: "assistant reply",
            sequenceIndex: 0
        )
        let workspace = WorkspaceModel(name: "Chat JSON Only", repoPaths: ["/tmp/root"])
        let session = ChatSession(name: "Current Session", messages: [message])
        let service = ChatDataService()

        let fileURL = try await service.saveChatSession(session, for: workspace)
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent().deletingLastPathComponent()) }

        let expectedWorkspaceRoot = profileRoot.appendingPathComponent("Workspaces", isDirectory: true).path + "/"
        XCTAssertTrue(fileURL.path.hasPrefix(expectedWorkspaceRoot), fileURL.path)
        XCTAssertFalse(fileURL.path.hasPrefix(realProfileRoot.path + "/"))

        let loaded = try await service.loadChatSession(from: fileURL)
        XCTAssertEqual(loaded.name, "Current Session")
        XCTAssertEqual(loaded.messages.count, 1)
        XCTAssertEqual(loaded.messages[0].rawText, "assistant reply")
    }

    func testOracleGroupFieldsSurviveSaveListingAndReload() async throws {
        let question = StoredMessage(isUser: true, rawText: "question", sequenceIndex: 0)
        let answer = StoredMessage(isUser: false, rawText: "partial answer", sequenceIndex: 1)
        let laneID = UUID()
        let group = OracleGroupMembership(
            groupID: UUID(),
            members: [
                .init(chatID: UUID(), modelRaw: "primary-model"),
                .init(chatID: laneID, modelRaw: "additional-model")
            ]
        )
        let outcome = OracleLaneOutcome(
            turnID: UUID(),
            status: .cancelled,
            message: "Stopped by the user",
            answerMessageID: answer.id
        )
        let lane = ChatSession(
            id: laneID,
            name: "Lane",
            messages: [question, answer],
            oracleGroup: group,
            oracleLaneOutcome: outcome
        )
        let workspace = WorkspaceModel(name: "Oracle Group", repoPaths: ["/tmp/root"])
        let service = ChatDataService()
        let fileURL = try await service.saveChatSession(lane, for: workspace)

        let listed = try await service.loadChatSessionStub(from: fileURL)
        XCTAssertEqual(listed.oracleGroup, group)
        XCTAssertEqual(listed.oracleLaneOutcome, outcome)

        var loaded = try await service.loadChatSession(from: fileURL)
        let stub = loaded.listStub()
        XCTAssertEqual(stub.oracleGroup, group)
        XCTAssertEqual(stub.oracleLaneOutcome, outcome)

        loaded.name = "Renamed lane"
        _ = try await service.saveChatSession(loaded, for: workspace)
        let reloaded = try await service.loadChatSession(from: fileURL)
        XCTAssertEqual(reloaded.name, "Renamed lane")
        XCTAssertEqual(reloaded.messages.map(\.id), [question.id, answer.id])
        XCTAssertEqual(reloaded.oracleGroup, group)
        XCTAssertEqual(reloaded.oracleLaneOutcome, outcome)

        // Stands in for a file saved by a later build that has a status this one doesn't.
        try String(contentsOf: fileURL, encoding: .utf8)
            .replacingOccurrences(of: #""status":"cancelled""#, with: #""status":"superseded""#)
            .write(to: fileURL, atomically: true, encoding: .utf8)
        let readAsFailed = OracleLaneOutcome(
            turnID: outcome.turnID,
            status: .failed,
            message: outcome.message,
            answerMessageID: outcome.answerMessageID
        )
        let listedUnknown = try await service.loadChatSessionStub(from: fileURL)
        XCTAssertEqual(listedUnknown.oracleLaneOutcome, readAsFailed)
        let loadedUnknown = try await service.loadChatSession(from: fileURL)
        XCTAssertEqual(loadedUnknown.oracleLaneOutcome, readAsFailed)
    }

    func testStoredMessageOmitsLegacyDelegateAndCombinedTextFields() throws {
        let original = StoredMessage(
            isUser: false,
            rawText: "base",
            sequenceIndex: 2
        )

        let encoded = try JSONEncoder().encode(original)
        let encodedString = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertFalse(encodedString.contains("delegateResults"), encodedString)
        XCTAssertFalse(encodedString.contains("combinedRawText"), encodedString)

        let decoded = try JSONDecoder().decode(StoredMessage.self, from: encoded)
        XCTAssertEqual(decoded.rawText, "base")
    }

    func testLegacyDelegateResultPayloadIsIgnoredInsteadOfFlattened() throws {
        let delegateID = UUID()
        let messageID = UUID()
        let payload = """
        {
          "id": "\(messageID.uuidString)",
          "isUser": false,
          "rawText": "base",
          "combinedRawText": "stale combined should not persist",
          "timestamp": 0,
          "sequenceIndex": 0,
          "delegateResults": [
            { "id": "\(delegateID.uuidString)", "text": "legacy delegate" }
          ]
        }
        """

        let decoded = try JSONDecoder().decode(StoredMessage.self, from: Data(payload.utf8))
        XCTAssertEqual(decoded.rawText, "base")

        let encoded = try JSONEncoder().encode(decoded)
        let encodedString = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertFalse(encodedString.contains("legacy delegate"), encodedString)
        XCTAssertFalse(encodedString.contains("combinedRawText"), encodedString)
        XCTAssertFalse(encodedString.contains("delegateResults"), encodedString)
    }

    func testLegacyChatSessionEditPayloadsAreIgnoredOnDecodeAndOmittedOnEncode() throws {
        let sessionID = UUID()
        let messageID = UUID()
        let payload = """
        {
          "id": "\(sessionID.uuidString)",
          "name": "Legacy Edit Session",
          "savedAt": 0,
          "messages": [
            {
              "id": "\(messageID.uuidString)",
              "isUser": false,
              "rawText": "assistant text",
              "timestamp": 0,
              "sequenceIndex": 0
            }
          ],
          "changedFilesByMessage": {
            "\(messageID.uuidString)": []
          },
          "delegateEditItemsByMessage": {
            "\(messageID.uuidString)": []
          }
        }
        """

        let decoded = try JSONDecoder().decode(ChatSession.self, from: Data(payload.utf8))
        XCTAssertEqual(decoded.messages.first?.rawText, "assistant text")

        let encoded = try JSONEncoder().encode(decoded)
        let encodedString = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertFalse(encodedString.contains("changedFilesByMessage"), encodedString)
        XCTAssertFalse(encodedString.contains("delegateEditItemsByMessage"), encodedString)
    }
}
