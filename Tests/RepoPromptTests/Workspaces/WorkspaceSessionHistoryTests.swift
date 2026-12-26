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
}
