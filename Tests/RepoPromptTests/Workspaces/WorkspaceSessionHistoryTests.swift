import os
@testable import RepoPromptApp
import XCTest

final class WorkspaceSessionHistoryTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var workspace = WorkspaceModel(name: "MyApp", repoPaths: [])

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func makeFolder(_ name: String, document: WorkspaceModel? = nil) throws -> URL {
        let directory = root.appendingPathComponent(WorkspaceDirectoryName.directoryName(name: name, id: workspace.id), isDirectory: true)
        let folder = directory.appendingPathComponent("AgentSessions", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let document {
            try JSONEncoder().encode(document).write(to: directory.appendingPathComponent("workspace.json"))
        }
        return folder
    }

    func testCaseOnlyRenameKeepsOneHistoryAndAllowsConsolidation() throws {
        let folder = try makeFolder(workspace.name, document: workspace)
        let session = AgentSession(id: UUID(), workspaceID: workspace.id, name: "Earlier")
        let file = folder.appendingPathComponent("AgentSession-\(session.id).json")
        try JSONEncoder().encode(session).write(to: file)
        workspace.name = "myapp"
        try XCTSkipIf(root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true)
        let location = try WorkspaceSessionLocation(workspace, root: root)
        XCTAssertEqual(location.folders, [folder])
        XCTAssertEqual(try location.consolidationFolder(), folder)
        XCTAssertEqual(try location.selectedFiles()[session.id], file)
    }

    func testDuplicateSelectionSurvivesRenameBack() throws {
        let registered = try makeFolder(workspace.name, document: workspace)
        let first = try makeFolder("Another")
        let current = try makeFolder("Renamed")
        let id = UUID()
        let filename = "AgentSession-\(id).json"
        let original = registered.appendingPathComponent(filename)
        let edited = current.appendingPathComponent(filename)
        try Data("old".utf8).write(to: original)
        try Data("old".utf8).write(to: edited)
        var logs: [String] = []
        func selected() throws -> URL? {
            try WorkspaceSessionLocation(workspace, root: root).selectedFiles(id: id) { logs.append($0) }[id]
        }

        workspace.name = "Renamed"
        XCTAssertEqual(try selected(), edited)
        XCTAssertTrue(logs.isEmpty)
        try Data("new".utf8).write(to: edited)
        XCTAssertEqual(try selected(), edited)
        workspace.name = "MyApp"
        XCTAssertEqual(try selected(), edited)
        let another = first.appendingPathComponent(filename)
        try Data("another".utf8).write(to: another)
        XCTAssertEqual(try selected(), another)
        workspace.name = "Renamed"
        XCTAssertEqual(try selected(), edited)
        XCTAssertEqual(try Data(contentsOf: original), Data("old".utf8))
        XCTAssertEqual(logs.count, 1)
        XCTAssertTrue(logs.first?.contains("Renamed") == true)
    }

    func testStorageWithoutOneDocumentKeepsExistingHistory() throws {
        let first = try makeFolder("First")
        let current = try makeFolder(workspace.name)
        XCTAssertEqual(try WorkspaceSessionLocation(workspace, root: root).primary, current)
        workspace.name = "Latest"
        XCTAssertEqual(try WorkspaceSessionLocation(workspace, root: root).primary, first)
        _ = try makeFolder("First", document: workspace)
        _ = try makeFolder("MyApp", document: workspace)
        let nested = try makeFolder("New/Name")
        workspace.name = "New/Name"
        let location = try WorkspaceSessionLocation(workspace, root: root)
        XCTAssertEqual(location.primary, nested)
        XCTAssertEqual(Set(location.folders), [first, current, nested])
        workspace.customStoragePath = first.deletingLastPathComponent()
        XCTAssertEqual(try WorkspaceSessionLocation(workspace, root: root).folders, [first])
    }

    func testWrongDocumentAndInvalidLocationsRefuseConsolidation() throws {
        let folder = try makeFolder(workspace.name, document: WorkspaceModel(name: "Unrelated", repoPaths: []))
        let id = UUID()
        let file = "AgentSession-\(id).json"
        try Data("unrelated".utf8).write(to: folder.appendingPathComponent(file))
        XCTAssertThrowsError(try WorkspaceSessionLocation(workspace, root: root).consolidationFolder())
        XCTAssertThrowsError(try WorkspaceSessionLocation(workspace, root: root).selectedFiles())
        let valid = try makeFolder("Valid", document: workspace).appendingPathComponent(file)
        try Data("saved".utf8).write(to: valid)
        let partial = try WorkspaceSessionLocation(workspace, root: root)
        XCTAssertEqual(try partial.selectedFiles(), [id: valid])
        XCTAssertThrowsError(try partial.selectedFiles(id: id))
        _ = try makeFolder(workspace.name, document: workspace)
        let other = try makeFolder("Other")
        try FileManager.default.removeItem(at: other)
        try FileManager.default.createSymbolicLink(at: other, withDestinationURL: folder)
        XCTAssertThrowsError(try WorkspaceSessionLocation(workspace, root: root).consolidationFolder())
    }

    func testRenameKeepsAgentEditsBesideTheOriginalDocument() async throws {
        let store = AgentSessionDataService()
        await store.test_setWorkspaceRootOverride(root)
        let primary = try makeFolder(workspace.name, document: workspace)
        let session = AgentSession(id: UUID(), workspaceID: workspace.id, name: "Initial")
        let original = try await store.saveAgentSession(session, for: workspace)
        let saved = try Data(contentsOf: original)
        workspace.name = "Renamed"
        let absent = try await store.loadAgentSession(id: UUID(), for: workspace)
        XCTAssertNil(absent)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
        let loaded = try await store.loadAgentSession(id: session.id, for: workspace)
        XCTAssertEqual(loaded?.name, session.name)
        XCTAssertEqual(try Data(contentsOf: original), saved)
        try await store.renameAgentSession(id: session.id, to: "Edited", for: workspace)
        XCTAssertEqual(try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: original)).name, "Edited")
        let fresh = AgentSession(id: UUID(), workspaceID: workspace.id, name: "New")
        let created = try await store.saveAgentSession(fresh, for: workspace)
        XCTAssertEqual(created.deletingLastPathComponent(), primary)
        let rows = try await store.listAgentSessionsMeta(for: workspace)
        XCTAssertEqual(Set(rows.map(\.name)), ["Edited", "New"])
    }

    private func write(_ session: AgentSession, in folder: URL) throws -> URL {
        let file = folder.appendingPathComponent("AgentSession-\(session.id).json")
        try JSONEncoder().encode(session).write(to: file)
        return file
    }

    func testSplitHistorySelectsBeforeLimitingAndKeepsEditsInTheirFolder() async throws {
        let store = AgentSessionDataService()
        await store.test_setWorkspaceRootOverride(root)
        let primary = try makeFolder("Original", document: workspace)
        let sibling = try makeFolder(workspace.name)
        let tab = UUID()
        var chat = AgentSession(workspaceID: workspace.id, composeTabID: tab, name: "Primary")
        let hidden = try write(chat, in: primary)
        let original = try Data(contentsOf: hidden)
        chat.name = "Sibling"
        chat.fileURL = hidden
        let shown = try write(chat, in: sibling)
        let unique = AgentSession(workspaceID: workspace.id, name: "Only here")
        let uniqueFile = try write(unique, in: sibling)
        let earlier = AgentSession(workspaceID: workspace.id, name: "Earlier", savedAt: .distantPast)
        let earlierFile = try write(earlier, in: primary)

        let recent = try await store.recentSessions(for: workspace, limit: 2)
        XCTAssertEqual(Set(recent.map(\.name)), ["Sibling", "Only here"])
        let stream = try await store.sidebarStreamMetadataRecords(for: workspace)
        XCTAssertEqual(stream.map(\.name).sorted(), ["Earlier", "Only here", "Sibling"])
        let loaded = try await store.loadAgentSession(id: chat.id, for: workspace)
        var edited = try XCTUnwrap(loaded)
        XCTAssertEqual(edited.name, "Sibling")
        try FileManager.default.removeItem(at: shown)
        edited.name = "Recreated"
        let saved = try await store.saveAgentSession(edited, for: workspace)
        XCTAssertEqual(saved, shown)
        XCTAssertEqual(try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: shown)).name, edited.name)
        XCTAssertEqual(try Data(contentsOf: hidden), original)
        try await store.renameAgentSession(id: earlier.id, to: "Before", for: workspace)
        try await store.renameAgentSession(id: unique.id, to: "After", for: workspace)
        for (file, name) in [(earlierFile, "Before"), (uniqueFile, "After")] {
            XCTAssertEqual(try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file)).name, name)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: primary.appendingPathComponent(uniqueFile.lastPathComponent).path))
        let index = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: primary.appendingPathComponent("AgentSessionIndex.json")))
        XCTAssertEqual(Set(index.entries.map(\.id)), [chat.id, earlier.id])
    }

    func testBoundChatMissingFromIndexRestoresWithoutRewritingLegacyData() async throws {
        let store = AgentSessionDataService()
        await store.test_setWorkspaceRootOverride(root)
        let folder = try makeFolder("Earlier", document: workspace)
        _ = try await store.saveAgentSession(AgentSession(name: "Indexed"), for: workspace)
        let tab = UUID()
        let item = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Keep this")
        var chat = AgentSession(composeTabID: tab, name: "Legacy").withItems([item])
        chat.serializationVersion = 1
        let file = try write(chat, in: folder)
        let before = try Data(contentsOf: file)
        let result = try await store.buildPrioritizedSidebarIndex(.init(
            workspace: workspace, tabNameByID: [tab: "Bound"], validTabIDs: [tab],
            boundSessionIDByTabID: [tab: chat.id], prioritizedTabID: tab
        ))
        XCTAssertEqual(result.preferredSessionIDByTabID[tab], chat.id)
        let restored = try await store.loadAgentSession(id: chat.id, for: workspace)
        XCTAssertEqual(restored?.items.map { $0.toItem().text }, ["Keep this"])
        let rows = try await store.sidebarStreamMetadataRecords(for: workspace)
        XCTAssertTrue(rows.contains { $0.id == chat.id && $0.itemCount == 1 })
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
    }

    func testOwnerChangeWhileWritingLeavesTheReplacementAlone() async throws {
        let store = AgentSessionDataService()
        await store.test_setWorkspaceRootOverride(root)
        let chat = AgentSession(workspaceID: workspace.id, name: "Mine")
        let saved = try await store.saveAgentSession(chat, for: workspace)
        let replacement = try JSONEncoder().encode(AgentSession(id: chat.id, workspaceID: UUID(), name: "Different owner"))
        await store.test_setBeforeSessionWriteHook { file in
            try? replacement.write(to: file, options: .atomic)
        }
        do {
            _ = try await store.saveAgentSession(chat, for: workspace)
            XCTFail("The writer replaced a chat belonging to another workspace.")
        } catch {
            XCTAssertEqual(try Data(contentsOf: saved), replacement)
        }
        do {
            _ = try await store.loadAgentSession(id: chat.id, for: workspace)
            XCTFail("A chat from a different workspace opened.")
        } catch {}
    }

    func testTabDeletionChecksTheShownStubAndKeepsTheOtherCopy() async throws {
        let store = AgentSessionDataService()
        await store.test_setWorkspaceRootOverride(root)
        let primary = try makeFolder("Earlier", document: workspace)
        let tab = UUID()
        var chat = AgentSession(workspaceID: workspace.id, composeTabID: tab, name: "Original")
        let hidden = try await store.saveAgentSession(chat, for: workspace)
        let before = try Data(contentsOf: hidden)
        let sibling = try makeFolder(workspace.name)
        chat.name = "Shown"
        let shown = try write(chat, in: sibling)
        _ = try await store.listAgentSessionsMeta(for: workspace)
        chat.composeTabID = UUID()
        _ = try write(chat, in: sibling)
        let replacement = try Data(contentsOf: shown)
        try await store.deleteAgentSessions(forComposeTabID: tab, for: workspace)
        XCTAssertEqual(try Data(contentsOf: shown), replacement)
        XCTAssertEqual(try Data(contentsOf: hidden), before)
        chat.composeTabID = tab
        _ = try write(chat, in: sibling)
        try await store.deleteAgentSessions(forComposeTabID: tab, for: workspace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shown.path))
        XCTAssertEqual(try Data(contentsOf: hidden), before)
        for (folder, ids) in [(primary, [chat.id]), (sibling, [])] {
            let index = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: folder.appendingPathComponent("AgentSessionIndex.json")))
            XCTAssertEqual(index.entries.map(\.id), ids)
        }
    }

    func testListingReportsWrongWorkspaceDocumentOnceAndKeepsReadableChats() async throws {
        let reports = OSAllocatedUnfairLock(initialState: [String]())
        let store = AgentSessionDataService { message in reports.withLock { $0.append(message) } }
        await store.test_setWorkspaceRootOverride(root)
        let valid = try makeFolder("Earlier", document: workspace)
        let wrong = try makeFolder(workspace.name, document: WorkspaceModel(name: "Other", repoPaths: []))
        _ = try write(AgentSession(name: "Readable"), in: valid)
        _ = try write(AgentSession(name: "Unrelated"), in: wrong)

        let rows = try await store.listAgentSessionsMeta(for: workspace)
        XCTAssertEqual(rows.map(\.name), ["Readable"])
        XCTAssertEqual(reports.withLock { $0 }, ["[Workspace] Some chats could not be listed for \(workspace.id)."])
    }

    func testRecentSessionsKeepsSelectedFilesWhenIndexScanFails() async throws {
        let primary = try makeFolder("Earlier", document: workspace)
        let sibling = try makeFolder(workspace.name)
        let id = UUID()
        _ = try write(AgentSession(id: id, name: "Hidden"), in: primary)
        _ = try write(AgentSession(id: id, name: "Shown"), in: sibling)
        _ = try write(AgentSession(name: "Earlier"), in: primary)

        // The duplicate notice comes after selection in the sibling. Keep its files
        // readable by name but make the index rebuild's directory scan fail.
        let store = AgentSessionDataService { _ in
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: sibling.path)
            } catch { XCTFail("Could not restrict the fixture directory: \(error)") }
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sibling.path) }
        await store.test_setWorkspaceRootOverride(root)
        let rows = try await store.recentSessions(for: workspace)
        XCTAssertThrowsError(try FileManager.default.contentsOfDirectory(atPath: sibling.path))
        XCTAssertEqual(rows.map(\.name).sorted(), ["Earlier", "Shown"])
    }

    func testTabLookupThrowsAndReportsOnceWhenItsOnlyFolderCannotBeListed() async throws {
        let reports = OSAllocatedUnfairLock(initialState: [String]())
        let store = AgentSessionDataService { message in reports.withLock { $0.append(message) } }
        await store.test_setWorkspaceRootOverride(root)
        let folder = try makeFolder(workspace.name, document: workspace)
        let tab = UUID()
        _ = try write(AgentSession(composeTabID: tab, name: "Saved"), in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        do {
            _ = try await store.findAgentSessionForTab(tab, for: workspace)
            XCTFail("The tab lookup succeeded without a complete folder scan.")
        } catch {}
        XCTAssertEqual(reports.withLock { $0 }, ["[Workspace] Some chats could not be listed for \(workspace.id)."])
    }

    func testUnreadableSiblingBlocksTheBoundChatButKeepsOtherRows() async throws {
        let store = AgentSessionDataService()
        await store.test_setWorkspaceRootOverride(root)
        let primary = try makeFolder(workspace.name, document: workspace)
        let other = AgentSession(workspaceID: workspace.id, composeTabID: UUID(), name: "Still readable")
        _ = try write(other, in: primary)
        let sibling = try makeFolder("Previous")
        let tab = UUID()
        let bound = AgentSession(workspaceID: workspace.id, composeTabID: tab, name: "Bound")
        _ = try write(bound, in: sibling)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sibling.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sibling.path) }
        let result = try await store.buildPrioritizedSidebarIndex(.init(
            workspace: workspace, tabNameByID: [tab: "Bound"], validTabIDs: [tab],
            boundSessionIDByTabID: [tab: bound.id], prioritizedTabID: tab
        ))
        XCTAssertNil(result.preferredSessionIDByTabID[tab])
        let rows = try await store.sidebarStreamMetadataRecords(for: workspace)
        XCTAssertEqual(rows.map(\.id), [other.id])
        do {
            _ = try await store.loadAgentSession(id: bound.id, for: workspace)
            XCTFail("An incomplete lookup reported a missing chat.")
        } catch {}
    }

    func testUnreadableChosenFileReportsFailureForItsIndexedTab() async throws {
        let store = AgentSessionDataService()
        await store.test_setWorkspaceRootOverride(root)
        let tab = UUID()
        let other = UUID()
        let chat = AgentSession(workspaceID: workspace.id, composeTabID: tab)
        let file = try await store.saveAgentSession(chat, for: workspace)
        let invalid = Data("unreadable".utf8)
        try invalid.write(to: file)
        let failures = await store.deleteAgentSessions(forComposeTabIDs: [tab, other], for: workspace)
        XCTAssertEqual(Set(failures.keys), [tab])
        XCTAssertEqual(try Data(contentsOf: file), invalid)
    }
}
