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

    func testHistoryLimitKeepsOrDropsWholeOracleGroups() async throws {
        XCTAssertEqual(
            UserDefaults.standard.integer(forKey: "chatHistoryLimit"),
            0,
            "The cases need the default limit of 50 conversations"
        )

        let lanesAcrossLimit = makeGroup(laneCount: 2)
        try await assertTwoListings(
            of: makeOrdinaryChats(49) + lanesAcrossLimit,
            unreadable: [lanesAcrossLimit[0]],
            keepNewest: 51,
            "unreadable lane at position 50, readable sibling at 51"
        )

        let lanesPastLimit = makeGroup(laneCount: 2)
        try await assertTwoListings(
            of: makeOrdinaryChats(50) + lanesPastLimit,
            unreadable: [lanesPastLimit[1]],
            keepNewest: 52,
            "readable lane at position 51, unreadable sibling at 52"
        )

        // The pair is conversation 49, so the ordinary chat behind it is the 50th and the last one is not.
        for unreadableIndex in 0 ... 1 {
            let lanesInsideLimit = makeGroup(laneCount: 2)
            try await assertTwoListings(
                of: makeOrdinaryChats(48) + lanesInsideLimit + makeOrdinaryChats(2),
                unreadable: [lanesInsideLimit[unreadableIndex]],
                keepNewest: 51,
                "50th conversation behind a pair whose lane \(unreadableIndex + 1) is unreadable"
            )
        }

        let unreadableLanes = makeGroup(laneCount: 2)
        try await assertTwoListings(
            of: makeOrdinaryChats(48) + unreadableLanes + makeOrdinaryChats(1),
            unreadable: unreadableLanes,
            keepNewest: 51,
            "50th conversation behind a group with no readable lane"
        )

        // The first chat of the older group wrongly lists the second chat of the newer group as its sibling.
        let newerLanes = makeGroup(laneCount: 2)
        var olderLanes = makeGroup(laneCount: 2)
        olderLanes[0].oracleGroup = try OracleGroupMembership(
            groupID: XCTUnwrap(olderLanes[0].oracleGroup).groupID,
            members: [olderLanes[0], newerLanes[1]].map { .init(chatID: $0.id, modelRaw: "model") }
        )
        try await assertTwoListings(
            of: makeOrdinaryChats(49) + newerLanes + olderLanes + makeOrdinaryChats(1),
            keepNewest: 53,
            "two groups that claim the same chat"
        )

        try await assertTwoListings(
            of: makeOrdinaryChats(50) + lanesPastLimit,
            running: lanesPastLimit[0].oracleGroup,
            keepNewest: 50,
            "running group survives only the first listing"
        )

        let lockedLanes = makeGroup(laneCount: 2)
        try await assertTwoListings(
            of: makeOrdinaryChats(50) + lockedLanes,
            locked: lockedLanes[0],
            keepNewest: 52,
            "group past the limit whose first lane can't be deleted"
        )

        try await assertTwoListings(
            of: makeGroup(laneCount: 3) + makeOrdinaryChats(49) + makeGroup(laneCount: 3),
            keepNewest: 52,
            "whole group inside the limit, whole group past it"
        )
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

    private func makeOrdinaryChats(_ count: Int) -> [ChatSession] {
        (0 ..< count).map { _ in ChatSession(name: "Ordinary") }
    }

    private func makeGroup(laneCount: Int) -> [ChatSession] {
        let laneIDs = (0 ..< laneCount).map { _ in UUID() }
        let group = OracleGroupMembership(
            groupID: UUID(),
            members: laneIDs.map { .init(chatID: $0, modelRaw: "model") }
        )
        return laneIDs.map { ChatSession(id: $0, name: "Lane", oracleGroup: group) }
    }

    /// Saves `chats`, given newest first, in a workspace of their own, lists it twice, and checks after
    /// each listing which files are left on disk and which it returned. Positions count from 1.
    @MainActor
    private func assertTwoListings(
        of chats: [ChatSession],
        unreadable: [ChatSession] = [],
        locked: ChatSession? = nil,
        running: OracleGroupMembership? = nil,
        keepNewest keptCount: Int,
        _ label: String,
        line: UInt = #line
    ) async throws {
        let workspace = WorkspaceModel(name: "History Limit", repoPaths: ["/tmp/root"])
        let service = ChatDataService()
        let newestDate = Date(timeIntervalSince1970: 1_700_000_000)
        var names: [String] = []
        var folder: URL?
        for (index, chat) in chats.enumerated() {
            let fileURL = try await service.saveChatSession(chat, for: workspace)
            if unreadable.contains(where: { $0.id == chat.id }) {
                try Data("{".utf8).write(to: fileURL)
            }
            try FileManager.default.setAttributes(
                [.modificationDate: newestDate.addingTimeInterval(TimeInterval(-60 * index))],
                ofItemAtPath: fileURL.path
            )
            if chat.id == locked?.id {
                try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: fileURL.path)
                addTeardownBlock {
                    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: fileURL.path)
                }
            }
            names.append(fileURL.lastPathComponent)
            folder = fileURL.deletingLastPathComponent()
        }

        let chatsFolder = try XCTUnwrap(folder)
        for listing in 1 ... 2 {
            let active = listing == 1 ? running : nil
            if let active {
                OracleViewModel.runningOracleGroupIDs.insert(active.groupID)
            }
            defer {
                if let active {
                    OracleViewModel.runningOracleGroupIDs.remove(active.groupID)
                }
            }
            let listed = try await service.listChatSessions(for: workspace)
            let expected = active == nil ? keptCount : chats.count
            let onDisk = try FileManager.default.contentsOfDirectory(atPath: chatsFolder.path)
            let deletedPositions = names.indices.filter { !onDisk.contains(names[$0]) }.map { $0 + 1 }
            XCTAssertEqual(
                deletedPositions,
                (expected ..< chats.count).map { $0 + 1 },
                "Deleted after listing \(listing): \(label)",
                line: line
            )
            XCTAssertEqual(
                listed.map(\.lastPathComponent),
                Array(names.prefix(expected)),
                "Returned by listing \(listing): \(label)",
                line: line
            )
        }
    }
}
