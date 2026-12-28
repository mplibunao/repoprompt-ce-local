import Combine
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

    func testRenamedWorkspaceSavesOpenedChatsInPlaceAndNewChatsBesideTheDocument() async throws {
        let service = ChatDataService()
        var workspace = WorkspaceModel(name: "Earlier", repoPaths: [])
        var chat = ChatSession(name: "Original")
        let originals = try await saveHistory([chat, ChatSession(name: "Earlier only")], in: workspace)
        let primary = originals[0].url.deletingLastPathComponent()
        try JSONEncoder().encode(workspace).write(to: primary.deletingLastPathComponent().appendingPathComponent("workspace.json"))

        workspace.name = "Renamed"
        let sibling = try createChatsFolder(for: workspace)
        let winner = sibling.appendingPathComponent(originals[0].url.lastPathComponent)
        chat.fileURL = originals[0].url
        chat.messages = [StoredMessage(isUser: false, rawText: "Sibling answer", sequenceIndex: 0)]
        try JSONEncoder().encode(chat).write(to: winner)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: winner.path)

        var opened = try await service.loadChatSession(id: chat.id, for: workspace)
        XCTAssertEqual(opened.messages.first?.rawText, "Sibling answer")
        XCTAssertEqual(opened.fileURL, winner)
        let fresh = ChatSession(name: "New")
        for _ in 1 ... 2 {
            let saved = try await service.saveChatSession(fresh, for: workspace)
            XCTAssertEqual(saved.deletingLastPathComponent(), primary)
        }
        opened.name = "First edit"
        let firstSave = try await service.saveChatSession(opened, for: workspace)
        XCTAssertEqual(firstSave, winner)

        var competing = workspace
        competing.name = "Another"
        let twin = try createChatsFolder(for: competing).appendingPathComponent(winner.lastPathComponent)
        try originals[0].bytes.write(to: twin)
        workspace.name = "Earlier"
        let selected = try await service.loadChatSession(id: chat.id, for: workspace)
        XCTAssertEqual(selected.fileURL, twin)
        opened.name = "Edited"
        let saved = try await service.saveChatSession(opened, for: workspace)
        XCTAssertEqual(saved, winner)
        let reopened = try await ChatDataService().loadChatSession(from: winner, for: workspace)
        XCTAssertEqual(reopened.name, "Edited")
        XCTAssertEqual(reopened.messages.first?.rawText, "Sibling answer")
        assertUnchanged(originals + [(twin, originals[0].bytes)])
    }

    func testCorruptSelectedChatDoesNotFallBackToItsReadableTwin() async throws {
        let service = ChatDataService()
        var workspace = WorkspaceModel(name: "Earlier", repoPaths: [])
        let chat = ChatSession(name: "Original")
        let originals = try await saveHistory([chat], in: workspace, unreadable: [chat])
        workspace.name = "Current"
        let twin = try createChatsFolder(for: workspace).appendingPathComponent(originals[0].url.lastPathComponent)
        let bytes = try JSONEncoder().encode(chat)
        try bytes.write(to: twin)

        let listed = try await service.listChatSessions(for: workspace)
        XCTAssertEqual(listed, [originals[0].url])
        let batch = await service.loadChatSessionStubs(from: listed, for: workspace, maxConcurrent: 1)
        XCTAssertTrue(batch.sessions.isEmpty)
        XCTAssertEqual(batch.failures.map(\.index), [0])
        do {
            _ = try await service.loadChatSession(id: chat.id, for: workspace)
            XCTFail("Loaded the readable twin")
        } catch ChatDataError.loadFailed {}
        do {
            _ = try await service.findSession(for: workspace, id: chat.id.uuidString)
            XCTFail("Exact lookup did not report the corrupt chat")
        } catch ChatDataError.loadFailed {}
        do {
            _ = try await service.saveChatSession(chat, for: workspace)
            XCTFail("Saved over the readable twin")
        } catch CocoaError.fileWriteFileExists {}
        var opened = chat
        opened.fileURL = originals[0].url
        do {
            _ = try await service.saveChatSession(opened, for: workspace)
            XCTFail("Saved over the corrupt chat")
        } catch ChatDataError.loadFailed {}
        assertUnchanged(originals + [(twin, bytes)])
    }

    func testSaveKeepsMessagesThatWereNeverLoaded() async throws {
        let service = ChatDataService()
        let workspace = WorkspaceModel(name: "Unread", repoPaths: [])
        var chat = ChatSession(workspaceID: workspace.id, messages: [StoredMessage(isUser: true, rawText: "Earlier", sequenceIndex: 0)])
        let url = try await service.saveChatSession(chat, for: workspace)
        // Earlier builds could write the count from before the first message.
        chat.messageCount = 0
        try JSONEncoder().encode(chat).write(to: url)

        var listed = try await service.loadChatSession(id: chat.id, for: workspace, stub: true)
        XCTAssertEqual(listed.effectiveMessageCount, 1)
        listed.messages = [StoredMessage(isUser: true, rawText: "Later", sequenceIndex: 0)]
        _ = try await service.saveChatSession(listed, for: workspace)
        let saved = try await service.loadChatSession(from: url)
        XCTAssertEqual(saved.messages.map(\.rawText), ["Earlier", "Later"])
        XCTAssertEqual(saved.messages.map(\.sequenceIndex), [0, 1])
    }

    func testSavesFromTwoWindowsKeepBothWindowsChanges() async throws {
        let workspace = WorkspaceModel(name: "Two windows", repoPaths: [])
        let firstWindow = ChatDataService()
        let secondWindow = ChatDataService()
        let messages = ["Question", "Answer", "Unwanted"].enumerated().map { index, text in
            StoredMessage(isUser: index == 0, rawText: text, sequenceIndex: index)
        }
        let url = try await firstWindow.saveChatSession(ChatSession(name: "Original", messages: messages), for: workspace)
        var first = try await firstWindow.loadChatSession(from: url, for: workspace)
        var second = try await secondWindow.loadChatSession(from: url, for: workspace)

        let ids = (tab: UUID(), agentSession: UUID(), agentRun: UUID())
        first.name = "Renamed"
        first.messages.removeLast()
        first.fileRecord.markRemoved([messages[2].id])
        first.messages.append(StoredMessage(isUser: true, rawText: "From the first window", sequenceIndex: 3))
        second.messages[1] = StoredMessage(id: messages[1].id, isUser: false, rawText: "Edited answer", sequenceIndex: 1)
        second.messages.append(StoredMessage(isUser: true, rawText: "From the second window", sequenceIndex: 3))
        second.composeTabID = ids.tab
        second.agentModeSessionID = ids.agentSession
        second.agentModeRunID = ids.agentRun
        for (window, chat) in [(firstWindow, first), (secondWindow, second)] {
            _ = try await window.saveChatSession(chat, for: workspace)
        }

        // Neither window has anything new now, so neither may take what the other one saved for a change of its own.
        for (label, window, chat) in [("first window", firstWindow, first), ("second window", secondWindow, second)] {
            _ = try await window.saveChatSession(chat, for: workspace)
            let saved = try await window.loadChatSession(from: url)
            XCTAssertEqual(saved.name, "Renamed", label)
            XCTAssertEqual(saved.composeTabID, ids.tab, label)
            XCTAssertEqual(saved.agentModeSessionID, ids.agentSession, label)
            XCTAssertEqual(saved.agentModeRunID, ids.agentRun, label)
            XCTAssertEqual(
                saved.messages.map(\.rawText),
                ["Question", "Edited answer", "From the first window", "From the second window"],
                label
            )
            XCTAssertEqual(saved.messages.map(\.sequenceIndex), [0, 1, 3, 4], label)
        }
    }

    func testSaveFromAnOlderWindowKeepsTheGroupStatusOfALaterTurn() async throws {
        let workspace = WorkspaceModel(name: "Group status", repoPaths: [])
        let olderWindow = ChatDataService()
        let newerWindow = ChatDataService()
        func completedTurn() -> OracleLaneOutcome {
            OracleLaneOutcome(turnID: UUID(), status: .completed, message: nil, answerMessageID: nil)
        }
        let id = UUID()
        let group = OracleGroupMembership(groupID: UUID(), members: [
            .init(chatID: id, modelRaw: "primary-model"),
            .init(chatID: UUID(), modelRaw: "additional-model")
        ])
        let url = try await olderWindow.saveChatSession(
            ChatSession(id: id, messages: [StoredMessage(isUser: true, rawText: "Question", sequenceIndex: 0)], oracleGroup: group, oracleLaneOutcome: completedTurn()),
            for: workspace
        )
        // The older window has only listed the chat.
        var older = try await olderWindow.loadChatSession(id: id, for: workspace, stub: true)
        var newer = try await newerWindow.loadChatSession(from: url, for: workspace)

        // A new question clears the status, and its answers set the next one.
        for (step, status) in [("asked", nil), ("answered", completedTurn())] {
            newer.oracleLaneOutcome = status
            let before = try await newerWindow.loadChatSession(from: url).oracleLaneOutcome
            _ = try await newerWindow.saveChatSession(newer, for: workspace, onlyDetails: true)
            let detailsSaved = try await newerWindow.loadChatSession(from: url)
            XCTAssertEqual(detailsSaved.oracleLaneOutcome, before, "\(step): the file doesn't have that turn's messages yet")
            _ = try await newerWindow.saveChatSession(newer, for: workspace)
            older.messages.append(StoredMessage(isUser: true, rawText: step, sequenceIndex: older.messages.count))
            _ = try await olderWindow.saveChatSession(older, for: workspace)
            let saved = try await newerWindow.loadChatSession(from: url)
            XCTAssertEqual(saved.oracleLaneOutcome, status, step)
            XCTAssertEqual(saved.messages.last?.rawText, step)
        }
    }

    @MainActor
    func testQueuedSavesOfOneWindowEndWithItsLatestCopy() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Queueing the saves synchronously requires Task.immediate") }
        let service = ChatDataService()
        let workspace = WorkspaceModel(name: "Queued saves", repoPaths: [])
        let answer = StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 0)
        let url = try await service.saveChatSession(ChatSession(messages: [answer]), for: workspace)
        var earlier = try await service.loadChatSession(from: url, for: workspace)
        var later = earlier
        let removed = StoredMessage(isUser: true, rawText: "Removed again", sequenceIndex: 1)
        earlier.messages = [StoredMessage(id: answer.id, isUser: false, rawText: "Half an answer", sequenceIndex: 0), removed]
        later.name = "Renamed"
        later.messages = [StoredMessage(id: answer.id, isUser: false, rawText: "Whole answer", sequenceIndex: 0)]

        // The later save has the higher priority, so nothing but the order of the calls can keep it last.
        let saves = ChatDataService.test_withFileSavesPaused { [earlier, later] in
            let first = Task.immediate(priority: .background) { @MainActor in try await service.saveChatSession(earlier, for: workspace) }
            later.fileRecord.markRemoved([removed.id])
            let second = Task.immediate(priority: .high) { @MainActor in try await service.saveChatSession(later, for: workspace) }
            return [first, second]
        }
        for save in saves {
            _ = try await save.value
        }
        let saved = try await service.loadChatSession(from: url)
        XCTAssertEqual(saved.name, "Renamed")
        XCTAssertEqual(saved.messages.map(\.rawText), ["Whole answer"])
    }

    func testSaveWithoutChangesLeavesTheFileAsItIs() async throws {
        let service = ChatDataService()
        let workspace = WorkspaceModel(name: "Unchanged", repoPaths: [])
        // Chats from a headless run store an empty list of paths, and an open chat has none.
        let message = StoredMessage(isUser: true, rawText: "Question", sequenceIndex: 0, allowedFilePaths: [])
        let url = try await service.saveChatSession(ChatSession(messages: [message]), for: workspace)
        let original = try Data(contentsOf: url)
        var opened = try await service.loadChatSession(from: url, for: workspace)
        opened.messages = await OracleViewModel.storedMessages(from: opened.messages.map(OracleViewModel.parseSingleRawMessage))
        XCTAssertNil(opened.messages[0].allowedFilePaths)

        _ = try await service.saveChatSession(opened, for: workspace)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testWaitingSaveDoesNotBringBackADeletedChat() async throws {
        let service = ChatDataService()
        let otherWindow = ChatDataService()
        let workspace = WorkspaceModel(name: "Deleted", repoPaths: [])
        let folder = try createChatsFolder(for: workspace)
        let cases: [(label: String, isSaved: Bool, knowsFile: Bool)] = [
            ("with a known file", true, true),
            ("before its first save", false, false),
            ("after a first save that hasn't reported its file yet", true, false)
        ]
        for (label, isSaved, knowsFile) in cases {
            var chat = ChatSession(workspaceID: workspace.id, messages: [StoredMessage(isUser: true, rawText: "Question")])
            let url = folder.appendingPathComponent("ChatSession-\(chat.id.uuidString).json")
            var otherCopy = chat
            if isSaved {
                _ = try await service.saveChatSession(chat, for: workspace)
                otherCopy = try await otherWindow.loadChatSession(from: url, for: workspace)
            }
            if knowsFile {
                chat = try await service.loadChatSession(from: url, for: workspace)
            }

            // A chat without a file has nothing to delete, so an error is fine. Only the file counts.
            try? await service.deleteChatSessionFile(chat, currentWorkspace: { workspace })
            _ = try? await service.saveChatSession(chat, for: workspace)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "Deleted \(label), saved by the same window")
            _ = try? await otherWindow.saveChatSession(otherCopy, for: workspace)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "Deleted \(label), saved by the other window")
        }
    }

    func testOnlyALoadedChatIsWrittenAgainWhenItsFileIsGone() async throws {
        let service = ChatDataService()
        let workspace = WorkspaceModel(name: "Lost file", repoPaths: [])
        let chat = ChatSession(workspaceID: workspace.id, messages: [StoredMessage(isUser: true, rawText: "Earlier", sequenceIndex: 0)])
        let url = try await service.saveChatSession(chat, for: workspace)
        let later = StoredMessage(isUser: true, rawText: "Later", sequenceIndex: 1)
        var listed = try await service.loadChatSession(id: chat.id, for: workspace, stub: true)
        listed.messages = [later]
        // A background chat gets its count back after a save, while its messages stay in memory.
        var loaded = try await service.loadChatSession(from: url, for: workspace).listStub()
        loaded.messages = chat.messages + [later]
        try FileManager.default.removeItem(at: url)

        do {
            _ = try await service.saveChatSession(listed, for: workspace)
            XCTFail("Wrote a chat without the messages it never loaded")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        _ = try await service.saveChatSession(loaded, for: workspace)
        let saved = try await service.loadChatSession(from: url)
        XCTAssertEqual(saved.messages.map(\.rawText), ["Earlier", "Later"])
    }

    func testNewChatPlacementWithMultipleOrNoWorkspaceDocuments() async throws {
        let root = ChatDataService.defaultWorkspaceRootURL()
        let cases = [
            (documents: true, custom: false, expected: "Current"),
            (documents: false, custom: false, expected: "Alpha"),
            (documents: true, custom: true, expected: "Custom")
        ]
        for (documents, custom, expected) in cases {
            var workspace = WorkspaceModel(name: "Current", repoPaths: [])
            func directory(_ name: String) -> URL {
                root.appendingPathComponent(WorkspaceDirectoryName.directoryName(name: name, id: workspace.id), isDirectory: true)
            }
            for name in ["Beta", "Alpha"] {
                let folder = directory(name)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if documents {
                    try JSONEncoder().encode(workspace).write(to: folder.appendingPathComponent("workspace.json"))
                }
            }
            if custom {
                workspace.customStoragePath = directory("Custom")
            }
            let saved = try await ChatDataService().saveChatSession(ChatSession(), for: workspace)
            let chats = directory(expected).appendingPathComponent("Chats", isDirectory: true)
            XCTAssertEqual(saved.deletingLastPathComponent(), chats, expected)
        }
    }

    func testShortIDLookupCountsMatchesAcrossFoldersWithinTheRequestedTab() async throws {
        let service = ChatDataService()
        var workspace = WorkspaceModel(name: "Earlier", repoPaths: [])
        let earlier = ChatSession(composeTabID: UUID(), shortID: "shared")
        let unreadable = ChatSession()
        let files = try await saveHistory([earlier, unreadable], in: workspace, unreadable: [unreadable])
        workspace.name = "Current"
        let folder = try createChatsFolder(for: workspace)
        let current = ChatSession(composeTabID: UUID(), shortID: "shared")
        let url = try await service.saveChatSession(current, for: workspace)
        XCTAssertEqual(url.deletingLastPathComponent(), folder)
        guard case .ambiguous = try await service.findSessionResult(for: workspace, id: "shared") else {
            return XCTFail("Both folders contain this short ID")
        }
        let match = try await service.findSession(for: workspace, id: " shared ", composeTabID: earlier.composeTabID)
        XCTAssertEqual(match?.fileURL, files[0].url)
        let wrongTab = try await service.findSession(for: workspace, id: current.id.uuidString, composeTabID: earlier.composeTabID)
        XCTAssertNil(wrongTab)
        try Data("{".utf8).write(to: folder.deletingLastPathComponent().appendingPathComponent("workspace.json"))
        do {
            _ = try await service.findSession(for: workspace, id: "shared")
            XCTFail("An incomplete lookup cannot establish uniqueness")
        } catch is DecodingError {}
    }

    func testScopedReadsRejectWrongIdentitiesAndKeepLegacyRowsInOrder() async throws {
        let service = ChatDataService()
        let workspace = WorkspaceModel(name: "Identity", repoPaths: [])
        let chats = makeOrdinaryChats(5)
        let urls = try await saveHistory(chats, in: workspace).map(\.url)
        try JSONEncoder().encode(chats[0]).write(to: urls[0])
        try JSONEncoder().encode(chats[0]).write(to: urls[1])
        try JSONEncoder().encode(ChatSession(id: chats[2].id, workspaceID: UUID())).write(to: urls[2])
        try JSONEncoder().encode(ChatSession(id: chats[3].id, oracleGroup: makeGroup(laneCount: 2)[0].oracleGroup)).write(to: urls[3])
        let batch = await service.loadChatSessionStubs(from: urls, for: workspace, maxConcurrent: 4)
        XCTAssertEqual(batch.failures.map(\.index), [1, 2, 3])
        XCTAssertEqual(batch.sessions.map(\.fileURL), [urls[0], urls[4]])
        XCTAssertEqual(batch.sessions.first?.workspaceID, workspace.id)
        for index in 1 ... 3 {
            do {
                _ = try await service.findSession(for: workspace, id: chats[index].id.uuidString)
                XCTFail("Invalid exact lookup at index \(index) returned without an error")
            } catch ChatDataError.loadFailed {}
        }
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

        var claimedLanes = makeGroup(laneCount: 2)
        claimedLanes[0].oracleGroup = nil
        try await assertTwoListings(
            of: makeOrdinaryChats(49) + [claimedLanes[0]] + makeOrdinaryChats(1) + [claimedLanes[1]],
            keepNewest: 51,
            "the last lane identifies the 50th chat as its sibling",
            skipping: [50]
        )

        try await assertTwoListings(
            of: makeGroup(laneCount: 3) + makeOrdinaryChats(49) + makeGroup(laneCount: 3),
            keepNewest: 52,
            "whole group inside the limit, whole group past it"
        )
    }

    func testOpenAndStashedTabsKeepWholeGroupsVisibleUntilUnbound() async throws {
        let service = ChatDataService()
        var workspace = WorkspaceModel(name: "Bindings", repoPaths: [])
        let open = makeGroup(laneCount: 2)
        let stashed = makeGroup(laneCount: 2)
        let ordinary = ChatSession(name: "Bound")
        let chats = makeOrdinaryChats(50) + open + stashed + [ordinary]
        let originals = try await saveHistory(chats, in: workspace)
        workspace.composeTabs = [ComposeTabState(activeChatSessionID: open[1].id), ComposeTabState(activeChatSessionID: ordinary.id)]
        workspace.stashedTabs = [StashedTab(tab: ComposeTabState(activeChatSessionID: stashed[0].id))]

        let bound = try await service.listChatSessions(for: workspace)
        XCTAssertEqual(bound, originals.map(\.url))
        assertUnchanged(originals)

        workspace.composeTabs[0].activeChatSessionID = nil
        workspace.composeTabs[1].activeChatSessionID = nil
        workspace.stashedTabs[0].tab.activeChatSessionID = nil
        let unbound = try await service.listChatSessions(for: workspace)
        XCTAssertEqual(unbound, originals.prefix(50).map(\.url))
        assertUnchanged(originals)
        for lane in open + stashed {
            let found = try await service.findSession(for: workspace, id: lane.id.uuidString)
            XCTAssertEqual(found?.id, lane.id)
        }
    }

    @MainActor
    func testReopeningWorkspaceKeepsTheBoundOracleGroupVisiblePastTheHistoryLimit() async throws {
        let window = WindowStateCompositionFactory.make(
            windowID: -2100,
            deferredInitialAgentSystemWorkspaceRefresh: true,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false
        )
        let manager = window.workspaceManager
        await manager.awaitInitialized()
        let oracle = window.oracleViewModel
        let tab = ComposeTabState()
        let other = ComposeTabState()
        var workspace = WorkspaceModel(name: "Bound group", repoPaths: [])
        var lanes = makeGroup(laneCount: 2)
        for index in lanes.indices {
            lanes[index].composeTabID = tab.id
            lanes[index].messages = [StoredMessage(isUser: false, rawText: "Answer \(index)", sequenceIndex: 0)]
        }
        let newer = (0 ..< 60).map { _ in ChatSession(composeTabID: other.id, name: "Newer") }
        _ = try await saveHistory(newer + lanes, in: workspace)
        workspace.composeTabs = [tab, other]
        workspace.composeTabs[0].activeChatSessionID = lanes[0].id
        workspace.activeComposeTabID = tab.id
        _ = try manager.saveWorkspaceToFile(workspace)

        var bindingAtSwitch: UUID?
        let token = manager.addWorkspaceDidSwitchListener(label: "binding") { snapshot in
            bindingAtSwitch = snapshot?.composeTabs.first { $0.id == tab.id }?.activeChatSessionID
        }
        defer { manager.removeWorkspaceDidSwitchListener(token) }
        let restored = expectation(description: "The window selected a chat after listing the workspace")
        let selection = oracle.$currentSessionID.first { id in
            id != nil && !oracle.sessions(forTabID: other.id).isEmpty
        }.sink { id in
            XCTAssertEqual(id, lanes[0].id)
            restored.fulfill()
        }
        defer { selection.cancel() }
        await manager.switchWorkspace(to: workspace, saveState: false)
        await fulfillment(of: [restored], timeout: 5)

        XCTAssertEqual(window.promptManager.activeComposeTabID, tab.id)
        XCTAssertEqual(bindingAtSwitch, lanes[0].id)
        XCTAssertEqual(oracle.currentSessionID, lanes[0].id)
        XCTAssertEqual(oracle.sessions(forTabID: other.id).count, 50)
        let eligible = AgentOraclePillLogic.eligibleSessions(
            sessions: oracle.sessions(forTabID: tab.id),
            streamingSessionIDs: oracle.streamingSessions,
            liveMessageCount: { oracle.liveMessageCount(for: $0) }
        )
        XCTAssertEqual(Set(eligible.map(\.id)), Set(lanes.map(\.id)))
        XCTAssertEqual(AgentOraclePillLogic.latestSession(in: eligible, streamingSessionIDs: oracle.streamingSessions)?.id, lanes[0].id)
    }

    func testOnlyPopulatedFoldersLiftTheHistoryLimitAfterRename() async throws {
        let service = ChatDataService()
        var workspace = WorkspaceModel(name: "Earlier", repoPaths: [])
        let originals = try await saveHistory(makeOrdinaryChats(51), in: workspace)
        workspace.name = "Renamed"
        let folder = try createChatsFolder(for: workspace)
        let earlier = try await service.listChatSessions(for: workspace)
        XCTAssertEqual(earlier, originals.prefix(50).map(\.url))
        assertUnchanged(originals)

        // The newer duplicate is in the primary folder. The earlier sibling wins.
        let duplicate = folder.appendingPathComponent(originals[50].url.lastPathComponent)
        let bytes = Data("{}".utf8)
        try bytes.write(to: duplicate, options: .withoutOverwriting)
        let split = try await service.listChatSessions(for: workspace)
        XCTAssertEqual(split, originals.map(\.url))
        assertUnchanged(originals + [(duplicate, bytes)])

        try FileManager.default.removeItem(at: duplicate)
        let current = try await service.saveChatSession(ChatSession(name: "Current only"), for: workspace)
        XCTAssertEqual(current.deletingLastPathComponent(), folder)
        let distinct = try await service.listChatSessions(for: workspace)
        XCTAssertEqual(distinct, [current] + originals.map(\.url))
        assertUnchanged(originals)
    }

    func testListingAnEmptyWorkspaceDoesNotCreateChats() async throws {
        let workspace = WorkspaceModel(name: "Empty", repoPaths: [])
        let folder = try WorkspaceSessionSidecarMigration.sessionFolder(
            named: "Chats", for: workspace, root: ChatDataService.defaultWorkspaceRootURL()
        )
        let files = try await ChatDataService().listChatSessions(for: workspace)
        XCTAssertEqual(files, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testRecentSessionsFilterByTabBeforeApplyingTheRowLimit() async throws {
        let service = ChatDataService()
        let workspace = WorkspaceModel(name: "Older tab", repoPaths: [])
        let tab = UUID()
        var lanes = makeGroup(laneCount: 2)
        lanes[0].composeTabID = tab
        lanes[1].composeTabID = tab
        let originals = try await saveHistory(makeOrdinaryChats(50) + lanes, in: workspace)
        let recent = try await service.recentSessions(for: workspace, limit: 1, composeTabID: tab)
        XCTAssertEqual(recent.map(\.id), [lanes[0].id])
        XCTAssertEqual(recent.first?.oracleGroup, lanes[0].oracleGroup)
        let latest = try await service.mostRecentSession(for: workspace, composeTabID: tab)
        XCTAssertEqual(latest?.id, lanes[0].id)
        assertUnchanged(originals)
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

    private func createChatsFolder(for workspace: WorkspaceModel) throws -> URL {
        let folder = try WorkspaceSessionSidecarMigration.sessionFolder(
            named: "Chats", for: workspace, root: ChatDataService.defaultWorkspaceRootURL()
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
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

    private typealias Original = (url: URL, bytes: Data)

    private func saveHistory(
        _ chats: [ChatSession],
        in workspace: WorkspaceModel,
        unreadable: [ChatSession] = []
    ) async throws -> [Original] {
        let service = ChatDataService()
        let newestDate = Date(timeIntervalSince1970: 1_700_000_000)
        var originals: [Original] = []
        for (index, chat) in chats.enumerated() {
            let fileURL = try await service.saveChatSession(chat, for: workspace)
            if unreadable.contains(where: { $0.id == chat.id }) {
                try Data("{".utf8).write(to: fileURL)
            }
            try FileManager.default.setAttributes(
                [.modificationDate: newestDate.addingTimeInterval(TimeInterval(-60 * index))],
                ofItemAtPath: fileURL.path
            )
            try originals.append((fileURL, Data(contentsOf: fileURL)))
        }

        return originals
    }

    private func assertUnchanged(_ originals: [Original], _ label: String = "", line: UInt = #line) {
        let changed = originals.indices.filter { (try? Data(contentsOf: originals[$0].url)) != originals[$0].bytes }
        XCTAssertEqual(changed, [], label, line: line)
    }

    @MainActor
    private func assertTwoListings(
        of chats: [ChatSession],
        unreadable: [ChatSession] = [],
        running: OracleGroupMembership? = nil,
        keepNewest keptCount: Int,
        _ label: String,
        skipping: Set<Int> = [],
        line: UInt = #line
    ) async throws {
        let workspace = WorkspaceModel(name: "History Limit", repoPaths: ["/tmp/root"])
        let service = ChatDataService()
        let originals = try await saveHistory(chats, in: workspace, unreadable: unreadable)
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
            let visible = originals.indices.filter { !skipping.contains($0) }.prefix(expected)
            assertUnchanged(originals, "Files changed after listing \(listing): \(label)", line: line)
            XCTAssertEqual(
                listed,
                visible.map { originals[$0].url },
                "Returned by listing \(listing): \(label)",
                line: line
            )
        }
    }
}
