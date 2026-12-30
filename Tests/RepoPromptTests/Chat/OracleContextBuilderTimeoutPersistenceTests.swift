import Foundation
@testable import RepoPromptApp
import XCTest

/// `persistContextBuilderTimeoutResponse` suspends twice (autosave drain, session save) and
/// the user can delete or reorder chats in between; these tests pin that the write lands on
/// the chat it was asked about, or nowhere.
@MainActor
final class OracleContextBuilderTimeoutPersistenceTests: XCTestCase {
    private static var nextFixtureWindowID = -1400

    private static func allocateFixtureWindowID() -> Int {
        nextFixtureWindowID -= 1
        return nextFixtureWindowID
    }

    func testDeletingTheChatDuringSaveThrowsInsteadOfWritingAnotherChat() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let seeded = try await fixture.seedFinalizedExchange()
        let decoy = ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Decoy")

        do {
            try await fixture.oracleViewModel.persistContextBuilderTimeoutResponse(
                "partial answer",
                queryID: seeded.answerID,
                sessionID: seeded.session.id,
                saveSession: { session in
                    fixture.oracleViewModel.sessions = [decoy]
                    return try await fixture.oracleViewModel.chatData.saveChatSession(session, for: fixture.workspace)
                }
            )
            XCTFail("Expected missingExactQuery once the chat was deleted mid-save")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .missingExactQuery)
        }

        XCTAssertEqual(fixture.oracleViewModel.sessions.map(\.id), [decoy.id])
        XCTAssertNil(fixture.oracleViewModel.sessions[0].fileURL)
        XCTAssertTrue(fixture.oracleViewModel.sessions[0].messages.isEmpty)
    }

    func testReorderingChatsDuringSaveStillUpdatesTheOriginalChat() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let seeded = try await fixture.seedFinalizedExchange()
        let decoy = ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Decoy")
        var savedURL: URL?

        try await fixture.oracleViewModel.persistContextBuilderTimeoutResponse(
            "partial answer",
            queryID: seeded.answerID,
            sessionID: seeded.session.id,
            saveSession: { session in
                fixture.oracleViewModel.sessions.insert(decoy, at: 0)
                if let index = fixture.oracleViewModel.sessions.firstIndex(where: { $0.id == seeded.session.id }) {
                    fixture.oracleViewModel.sessions[index].name = "Renamed while saving"
                }
                let url = try await fixture.oracleViewModel.chatData.saveChatSession(session, for: fixture.workspace)
                savedURL = url
                return url
            }
        )

        XCTAssertEqual(fixture.oracleViewModel.sessions.map(\.id), [decoy.id, seeded.session.id])
        XCTAssertNil(fixture.oracleViewModel.sessions[0].fileURL)
        XCTAssertTrue(fixture.oracleViewModel.sessions[0].messages.isEmpty)

        let updated = fixture.oracleViewModel.sessions[1]
        XCTAssertEqual(updated.name, "Renamed while saving")
        XCTAssertEqual(updated.fileURL, savedURL)
        XCTAssertEqual(
            updated.messages.first(where: { $0.id == seeded.answerID })?.rawText,
            "partial answer"
        )
        try await assertShowsATurnFromAnotherWindow(updated, in: fixture)
    }

    func testRemovingTheAnswerWhileAutosavesDrainThrows() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let seeded = try await fixture.seedFinalizedExchange()
        // A resend drops the finalized answer from the same chat. Reloading a copy of the chat
        // that lacks the answer reproduces that from disk, and running it as a tracked autosave
        // lands it exactly while the drain is suspended.
        var resent = seeded.session
        resent.messages = seeded.session.messages.filter(\.isUser)
        let resentURL = try resent.replaceFile()
        fixture.oracleViewModel.scheduleTrackedAutosave(for: seeded.session) {
            await fixture.oracleViewModel.loadChatSession(from: resentURL)
        }

        do {
            try await fixture.oracleViewModel.persistContextBuilderTimeoutResponse(
                "partial answer",
                queryID: seeded.answerID,
                sessionID: seeded.session.id,
                saveSession: { session in
                    XCTFail("Nothing should be saved once the answer is gone")
                    return try await fixture.oracleViewModel.chatData.saveChatSession(session, for: fixture.workspace)
                }
            )
            XCTFail("Expected missingExactQuery once the answer was removed")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .missingExactQuery)
        }
    }

    func testRemovingTheAnswerWhileSavingThrowsAndRefreshesTheFile() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let seeded = try await fixture.seedFinalizedExchange()
        var firstSave: [Date] = []

        do {
            try await fixture.oracleViewModel.persistContextBuilderTimeoutResponse(
                "partial answer",
                queryID: seeded.answerID,
                sessionID: seeded.session.id,
                saveSession: { session in
                    let chatData = fixture.oracleViewModel.chatData
                    let url = try await chatData.saveChatSession(session, for: fixture.workspace)
                    // The user removes the answer once, after the first save has written it and before
                    // that save returns, which is the state the guard must detect. The awaited repair
                    // that follows must not be disturbed again.
                    if firstSave.isEmpty {
                        firstSave = try await [session.savedAt, chatData.loadChatSession(from: url).savedAt]
                        await fixture.oracleViewModel.removeMessage(seeded.answerID, from: seeded.session.id)
                    }
                    return url
                }
            )
            XCTFail("Expected missingExactQuery once the answer was removed during the save")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .missingExactQuery)
        }

        let live = try XCTUnwrap(fixture.oracleViewModel.sessions.first(where: { $0.id == seeded.session.id }))
        XCTAssertFalse(live.messages.contains(where: { $0.rawText.contains("partial answer") }))
        let onDisk = try await fixture.oracleViewModel.chatData.loadChatSession(from: XCTUnwrap(live.fileURL))
        XCTAssertEqual(onDisk.messages.map(\.rawText), ["question"])
        XCTAssertEqual([live.savedAt, onDisk.savedAt], firstSave, "The times in the window and in the file")
        try await assertShowsATurnFromAnotherWindow(live, in: fixture)
    }

    func testRemovingTheQuestionWhileSavingKeepsTheChatsTime() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let seeded = try await fixture.seedFinalizedExchange()
        let questionID = try XCTUnwrap(seeded.session.messages.first?.id)
        var firstSave: [Date] = []

        try await oracle.persistContextBuilderTimeoutResponse(
            "partial answer",
            queryID: seeded.answerID,
            sessionID: seeded.session.id,
            saveSession: { session in
                let url = try await oracle.chatData.saveChatSession(session, for: fixture.workspace)
                if firstSave.isEmpty {
                    firstSave = try await [session.savedAt, oracle.chatData.loadChatSession(from: url).savedAt]
                    await oracle.removeMessage(questionID, from: seeded.session.id)
                }
                return url
            }
        )

        let live = try XCTUnwrap(oracle.sessions.first { $0.id == seeded.session.id })
        let onDisk = try await oracle.chatData.loadChatSession(from: XCTUnwrap(live.fileURL))
        XCTAssertEqual(onDisk.messages.map(\.rawText), ["partial answer"])
        XCTAssertEqual([live.savedAt, onDisk.savedAt], firstSave, "The times in the window and in the file")
    }

    func testATurnAddedWhileSavingSurvivesInTheTranscript() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let seeded = try await fixture.seedFinalizedExchange()
        var extended = seeded.session.addingTurn(afterAnswer: seeded.answerID)
        extended.savedAt = .distantFuture
        let extendedURL = try extended.replaceFile()
        var turnLanded = false

        try await fixture.oracleViewModel.persistContextBuilderTimeoutResponse(
            "partial answer",
            queryID: seeded.answerID,
            sessionID: seeded.session.id,
            saveSession: { session in
                // The user's next turn lands while the first save is suspended; the corrective
                // save that follows must not be disturbed again.
                if !turnLanded {
                    turnLanded = true
                    await fixture.oracleViewModel.loadChatSession(from: extendedURL)
                }
                return try await fixture.oracleViewModel.chatData.saveChatSession(session, for: fixture.workspace)
            }
        )
        XCTAssertTrue(turnLanded)

        let live = try XCTUnwrap(fixture.oracleViewModel.sessions.first(where: { $0.id == seeded.session.id }))
        XCTAssertEqual(live.messages.count, 3)
        XCTAssertTrue(live.messages.contains(where: { $0.rawText == "follow-up question" }))
        XCTAssertEqual(live.savedAt, .distantFuture, "The save doesn't take the later turn's time back")

        // The corrective save is awaited, so the file already carries the added turn.
        let onDisk = try await fixture.oracleViewModel.chatData.loadChatSession(from: XCTUnwrap(live.fileURL))
        XCTAssertEqual(onDisk.messages.count, 3)
        XCTAssertTrue(onDisk.messages.contains(where: { $0.rawText == "follow-up question" }))
        XCTAssertTrue(onDisk.messages.contains(where: { $0.rawText == "partial answer" }))
        try await assertShowsATurnFromAnotherWindow(live, in: fixture)
    }

    func testAnEditSavedDuringTheFirstSaveDoesNotLeaveTheChatUnsaved() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let seeded = try await fixture.seedFinalizedExchange()
        let questionID = try XCTUnwrap(seeded.session.messages.first?.id)

        try await oracle.persistContextBuilderTimeoutResponse(
            "partial answer",
            queryID: seeded.answerID,
            sessionID: seeded.session.id,
            saveSession: { session in
                oracle.updateMessage(withId: questionID) { $0.updateContent("edited question") }
                oracle.autosaveChatHistory(for: seeded.session.id)
                return try await oracle.chatData.saveChatSession(session, for: fixture.workspace)
            }
        )
        await oracle.drainTrackedAutosaves(for: fixture.workspace.id)

        let live = try XCTUnwrap(oracle.sessions.first { $0.id == seeded.session.id })
        let onDisk = try await oracle.chatData.loadChatSession(from: XCTUnwrap(live.fileURL))
        XCTAssertEqual(onDisk.messages.map(\.rawText), ["edited question", "partial answer"])
        try await assertShowsATurnFromAnotherWindow(live, in: fixture)
    }

    func testForksOfTheAnswerDoNotStopItsSaves() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let seeded = try await fixture.seedFinalizedExchange()
        let chatID = seeded.session.id
        let extendedURL = try seeded.session.addingTurn(afterAnswer: seeded.answerID).replaceFile()
        // A fork is the last chat to load the answer's ID. One comes before the first save, the other before the second.
        let forked = await oracle.forkChatSession(from: seeded.answerID, in: chatID)
        let earlier = try XCTUnwrap(forked)
        oracle.pinSession(earlier)
        var saveCount = 0

        try await oracle.persistContextBuilderTimeoutResponse(
            "partial answer",
            queryID: seeded.answerID,
            sessionID: chatID,
            saveSession: { session in
                saveCount += 1
                if saveCount == 1 {
                    await oracle.loadChatSession(from: extendedURL)
                    await oracle.forkChatSession(from: seeded.answerID, in: chatID)
                }
                return try await oracle.chatData.saveChatSession(session, for: fixture.workspace)
            }
        )
        XCTAssertEqual(saveCount, 2)
        let saved = try await oracle.chatData.loadChatSession(from: extendedURL)
        XCTAssertEqual(saved.messages.map(\.rawText), ["question", "partial answer", "follow-up question"])
        XCTAssertEqual(oracle.messagesSnapshot(for: earlier).map(\.content), ["question", "truncated"])
    }

    func testAnEditDuringTheRepairStaysUnsavedIfItsOwnSaveFails() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let seeded = try await fixture.seedFinalizedExchange()
        let chatID = seeded.session.id
        let questionID = try XCTUnwrap(seeded.session.messages.first?.id)
        let url = try XCTUnwrap(seeded.session.fileURL)
        let folder = url.deletingLastPathComponent().path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        var saveCount = 0

        do {
            try await oracle.persistContextBuilderTimeoutResponse(
                "partial answer",
                queryID: seeded.answerID,
                sessionID: chatID,
                saveSession: { session in
                    saveCount += 1
                    if saveCount == 1 {
                        await oracle.removeMessage(seeded.answerID, from: chatID)
                    }
                    let url = try await oracle.chatData.saveChatSession(session, for: fixture.workspace)
                    if saveCount == 2 {
                        oracle.updateMessage(withId: questionID) { $0.updateContent("edited question") }
                        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
                        oracle.autosaveChatHistory(for: chatID)
                        await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
                        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
                    }
                    return url
                }
            )
            XCTFail("Expected missingExactQuery once the answer was removed during the save")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .missingExactQuery)
        }
        XCTAssertEqual(saveCount, 2)
        let outdated = try await oracle.chatData.loadChatSession(from: url)
        XCTAssertEqual(outdated.messages.map(\.rawText), ["question"])

        oracle.refreshOracleChat(outdated)
        XCTAssertEqual(oracle.messagesSnapshot(for: chatID).map(\.content), ["edited question"])
        oracle.autosaveChatHistory(for: chatID)
        await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
        let saved = try await oracle.chatData.loadChatSession(from: url)
        XCTAssertEqual(saved.messages.map(\.rawText), ["edited question"])
    }

    /// A chat that counts as unsaved would keep its own messages.
    private func assertShowsATurnFromAnotherWindow(_ chat: ChatSession, in fixture: Fixture, line: UInt = #line) async throws {
        let oracle = fixture.oracleViewModel
        let url = try XCTUnwrap(chat.fileURL)
        let otherWindow = ChatDataService()
        var copy = try await otherWindow.loadChatSession(from: url)
        copy.messages.append(StoredMessage(isUser: true, rawText: "from another window", sequenceIndex: copy.messages.count))
        _ = try await otherWindow.saveChatSession(copy, for: fixture.workspace)
        try await oracle.refreshOracleChat(oracle.chatData.loadChatSession(from: url))
        XCTAssertEqual(oracle.messagesSnapshot(for: chat.id).last?.content, "from another window", line: line)
    }

    func testDeletingTheChatDuringTheCorrectiveSaveThrows() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let seeded = try await fixture.seedFinalizedExchange()
        let extendedURL = try seeded.session.addingTurn(afterAnswer: seeded.answerID).replaceFile()
        let decoy = ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Decoy")
        var saveCount = 0

        do {
            try await fixture.oracleViewModel.persistContextBuilderTimeoutResponse(
                "partial answer",
                queryID: seeded.answerID,
                sessionID: seeded.session.id,
                saveSession: { session in
                    saveCount += 1
                    // A turn lands during the first save, which forces the corrective save; the
                    // chat is deleted while that second save is suspended.
                    if saveCount == 1 {
                        await fixture.oracleViewModel.loadChatSession(from: extendedURL)
                    } else {
                        fixture.oracleViewModel.sessions = [decoy]
                    }
                    return try await fixture.oracleViewModel.chatData.saveChatSession(session, for: fixture.workspace)
                }
            )
            XCTFail("Expected missingExactQuery once the chat was deleted during the corrective save")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .missingExactQuery)
        }

        XCTAssertEqual(saveCount, 2)
        XCTAssertEqual(fixture.oracleViewModel.sessions.map(\.id), [decoy.id])
        XCTAssertNil(fixture.oracleViewModel.sessions[0].fileURL)
    }

    func testLeavingTheChatSavesWhatAFailedRepairDidNot() async throws {
        for answerRemoved in [false, true] {
            let fixture = try await makeFixture()
            defer { fixture.cleanup() }
            let oracle = fixture.oracleViewModel
            let seeded = try await fixture.seedFinalizedExchange()
            let questionID = try XCTUnwrap(seeded.session.messages.first?.id)
            var changed = seeded.session.addingTurn(afterAnswer: seeded.answerID)
            if answerRemoved {
                changed.messages = seeded.session.messages.filter(\.isUser)
            }
            let url = try changed.replaceFile()
            var saveCount = 0

            do {
                try await oracle.persistContextBuilderTimeoutResponse(
                    "partial answer",
                    queryID: seeded.answerID,
                    sessionID: seeded.session.id,
                    saveSession: { session in
                        saveCount += 1
                        // The first save writes the chat from before the edit, and the save that repairs it fails.
                        guard saveCount == 1 else { throw CocoaError(.fileWriteOutOfSpace) }
                        await oracle.loadChatSession(from: url)
                        oracle.updateMessage(withId: questionID) { $0.updateContent("edited question") }
                        return try await oracle.chatData.saveChatSession(session, for: fixture.workspace)
                    }
                )
                XCTFail("Expected the failed repair to throw")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteOutOfSpace)
            }
            let outdated = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(outdated.messages.first?.rawText, "question", "answer removed: \(answerRemoved)")

            let prompts = fixture.composition.promptManager
            let blank = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Blank")
            try await prompts.switchComposeTab(XCTUnwrap(blank).id)
            await oracle.ensureActiveSessionForCurrentTab()
            await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
            let saved = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(saved.messages.first?.rawText, "edited question", "answer removed: \(answerRemoved)")
        }
    }

    func testFinalizedAssistantContentReadsTheProcessedMessage() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let seeded = try await fixture.seedFinalizedExchange()
        let userID = try XCTUnwrap(seeded.session.messages.first(where: \.isUser)?.id)

        XCTAssertEqual(
            fixture.oracleViewModel.finalizedAssistantContent(for: seeded.answerID, in: seeded.session.id),
            "truncated"
        )
        XCTAssertNil(fixture.oracleViewModel.finalizedAssistantContent(for: userID, in: seeded.session.id))
        XCTAssertNil(fixture.oracleViewModel.finalizedAssistantContent(for: seeded.answerID, in: UUID()))
    }

    func testQueryScopedCancelIgnoresASessionWhoseActiveQueryDiffers() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let seeded = try await fixture.seedFinalizedExchange()

        // Nothing is streaming, so the active query is nil and a stale query id must not cancel.
        await fixture.oracleViewModel.cancelStreaming(in: seeded.session.id, ifActiveQueryIs: seeded.answerID)
        XCTAssertEqual(
            fixture.oracleViewModel.finalizedAssistantContent(for: seeded.answerID, in: seeded.session.id),
            "truncated"
        )
    }

    private func makeFixture() async throws -> Fixture {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let composition = WindowStateCompositionFactory.make(
            windowID: Self.allocateFixtureWindowID(),
            deferredInitialAgentSystemWorkspaceRefresh: true,
            sharedMCPService: MCPService()
        )
        await composition.workspaceManager.awaitInitialized()

        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OracleContextBuilderTimeoutPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)

        var workspace = try XCTUnwrap(composition.workspaceManager.activeWorkspace)
        let tabID = UUID()
        workspace.customStoragePath = storageRoot
        workspace.composeTabs = [ComposeTabState(id: tabID)]
        workspace.activeComposeTabID = tabID
        if let index = composition.workspaceManager.workspaces.firstIndex(where: { $0.id == workspace.id }) {
            composition.workspaceManager.workspaces[index] = workspace
        }
        composition.workspaceManager.activeWorkspace = workspace
        composition.promptManager.loadComposeTabsFromWorkspace(workspace)
        await composition.oracleViewModel.loadSessionsFromWorkspace()
        composition.oracleViewModel.sessions = []

        return Fixture(composition: composition, workspace: workspace, tabID: tabID, storageRoot: storageRoot)
    }

    @MainActor
    private struct Fixture {
        let composition: WindowStateComposition
        let workspace: WorkspaceModel
        let tabID: UUID
        let storageRoot: URL

        var oracleViewModel: OracleViewModel {
            composition.oracleViewModel
        }

        /// Saves a chat with one finalized question/answer pair to disk and loads it back, which is
        /// the only route that registers the answer in the view model's private message store.
        func seedFinalizedExchange() async throws -> (session: ChatSession, answerID: UUID) {
            let answerID = UUID()
            var session = ChatSession(workspaceID: workspace.id, composeTabID: tabID, name: "Seeded")
            session.messages = [
                StoredMessage(
                    id: UUID(),
                    isUser: true,
                    rawText: "question",
                    timestamp: Date(),
                    sequenceIndex: 0,
                    allowedFilePaths: nil,
                    promptTokens: nil,
                    completionTokens: nil,
                    cost: nil,
                    modelName: nil
                ),
                StoredMessage(
                    id: answerID,
                    isUser: false,
                    rawText: "truncated",
                    timestamp: Date(),
                    sequenceIndex: 1,
                    allowedFilePaths: nil,
                    promptTokens: nil,
                    completionTokens: nil,
                    cost: nil,
                    modelName: nil
                )
            ]
            let fileURL = try await oracleViewModel.chatData.saveChatSession(session, for: workspace)
            await oracleViewModel.loadChatSession(from: fileURL)
            let loaded = try XCTUnwrap(oracleViewModel.sessions.first(where: { $0.id == session.id }))
            return (loaded, answerID)
        }

        func cleanup() {
            oracleViewModel.sessions = []
            try? FileManager.default.removeItem(at: storageRoot)
        }
    }
}

private extension ChatSession {
    /// Plays another window. A copy saved through the app would be merged into the file instead.
    func replaceFile() throws -> URL {
        let url = try XCTUnwrap(fileURL)
        try JSONEncoder().encode(self).write(to: url)
        return url
    }

    /// Loading a copy of the chat stands in for the live store gaining a turn, so the copy carries the
    /// marked answer the way the live store already does at that point.
    func addingTurn(afterAnswer answerID: UUID) -> ChatSession {
        var copy = self
        copy.messages = messages.map { message in
            guard message.id == answerID else { return message }
            return StoredMessage(
                id: message.id,
                isUser: false,
                rawText: "partial answer",
                timestamp: message.timestamp,
                sequenceIndex: message.sequenceIndex
            )
        }
        copy.messages.append(StoredMessage(isUser: true, rawText: "follow-up question", sequenceIndex: 2))
        return copy
    }
}
