import Darwin
import Foundation
import os

/// New chats go to the primary folder. Existing sibling copies
/// come first so renaming back doesn't hide edits made under the newer name.
struct WorkspaceSessionLocation {
    struct SplitHistory: Error {}
    private struct Owner: Decodable { let id: UUID }
    private static let logged = OSAllocatedUnfairLock(initialState: Set<String>())

    private(set) var lookupError: Error?
    let workspaceID: UUID
    let primary: URL
    let folders: [URL]
    private let prefix: String

    init(_ workspace: WorkspaceModel, root: URL, family: String = "AgentSessions") throws {
        workspaceID = workspace.id
        prefix = family == "AgentSessions" ? "AgentSession-" : "ChatSession-"
        let (destination, readable) = try Self.directories(workspace, root: root.standardizedFileURL, error: &lookupError)
        primary = destination.appendingPathComponent(family, isDirectory: true)
        var available: [URL] = []
        for directory in readable {
            let folder = directory.appendingPathComponent(family, isDirectory: true)
            do {
                try WorkspaceStoragePaths.requireProfileLocation(folder, within: root)
                guard try Self.entry(folder, mode_t(S_IFDIR)) != nil else { continue }
                available.append(folder)
            } catch { lookupError = error }
        }
        folders = available
    }

    @discardableResult
    static func entry(_ url: URL, _ kind: mode_t) throws -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            guard errno != ENOENT else { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == kind else { throw CocoaError(.fileReadUnknown) }
        return info
    }

    private static func directories(_ workspace: WorkspaceModel, root: URL, error failure: inout Error?) throws -> (URL, [URL]) {
        if workspace.customStoragePath != nil {
            let custom = try WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: root)
            try entry(custom, mode_t(S_IFDIR))
            _ = try registered(custom, id: workspace.id)
            return (custom, [custom])
        }

        var named = root
        let name = WorkspaceDirectoryName.directoryName(name: workspace.name, id: workspace.id)
        for part in name.components(separatedBy: "/") {
            guard !part.isEmpty, part != ".", part != "..", !part.utf8.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
            named.appendPathComponent(part, isDirectory: true)
            try entry(named, mode_t(S_IFDIR))
        }
        guard named.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        guard try entry(root, mode_t(S_IFDIR)) != nil else { return (named, []) }
        let matches = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { WorkspaceDirectoryName.parse($0).id == workspace.id }.map { root.appendingPathComponent($0, isDirectory: true) }
        var existing: [URL] = []
        var documents: [URL] = []
        var seen: [String: URL] = [:]
        for url in matches + [named] {
            do {
                guard let info = try entry(url, mode_t(S_IFDIR)) else { continue }
                let key = "\(info.st_dev):\(info.st_ino)"
                if let listed = seen[key] {
                    named = url == named ? listed : named
                    continue
                }
                seen[key] = url
                if try registered(url, id: workspace.id) {
                    documents.append(url)
                }
                existing.append(url)
            } catch { failure = error }
        }
        if documents.count > 1 {
            print("[Workspace] Multiple documents for \(workspace.id). Saving new chats under the current name.")
        }
        let fallback = existing.contains(named) ? named : existing.min { $0.path < $1.path } ?? named
        let primary = documents.count == 1 ? documents[0] : (documents.isEmpty ? fallback : named)
        let siblings = existing.filter { $0 != primary }.sorted {
            ($0 == named ? 0 : 1, $0.path) < ($1 == named ? 0 : 1, $1.path)
        }
        return (primary, siblings + existing.filter { $0 == primary })
    }

    private static func registered(_ directory: URL, id: UUID) throws -> Bool {
        let file = directory.appendingPathComponent("workspace.json")
        guard try entry(file, mode_t(S_IFREG)) != nil else { return false }
        guard try JSONDecoder().decode(Owner.self, from: Data(contentsOf: file)).id == id else { throw CocoaError(.fileReadCorruptFile) }
        return true
    }

    func consolidationFolder() throws -> URL {
        if let lookupError {
            throw lookupError
        }
        for folder in folders where folder != primary {
            guard try files(in: folder).isEmpty else { throw SplitHistory() }
        }
        return primary
    }

    private func files(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(prefix) && $0.lowercased().hasSuffix(".json") }.map { folder.appendingPathComponent($0) }
    }

    func selectedFiles(id: UUID? = nil, requireComplete: Bool = false, report: (String) -> Void = { print($0) }) throws -> [UUID: URL] {
        try selection(id: id, requireComplete: requireComplete, report: report).files
    }

    func selection(
        id: UUID? = nil,
        requireComplete: Bool = false,
        report: (String) -> Void = { print($0) }
    ) throws -> (files: [UUID: URL], populatedFolders: Int) {
        var populatedFolders = 0
        var chosen: [UUID: URL] = [:]
        var failure = lookupError
        for folder in folders {
            let candidates: [URL]
            do {
                candidates = try id.map { [folder.appendingPathComponent(prefix + $0.uuidString + ".json")] } ?? files(in: folder)
            } catch {
                failure = error
                continue
            }
            var populated = false
            for file in candidates {
                do {
                    guard try Self.entry(file, mode_t(S_IFREG)) != nil else { continue }
                } catch {
                    failure = error
                    continue
                }
                let name = file.lastPathComponent
                guard let id = UUID(uuidString: String(file.deletingPathExtension().lastPathComponent.dropFirst(prefix.count))) else { continue }
                populated = true
                if let shown = chosen[id] {
                    let key = "\(workspaceID)/\(name)"
                    let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    let sameSize = try shown.resourceValues(forKeys: [.fileSizeKey]).fileSize == size
                    if !sameSize || !FileManager.default.contentsEqual(atPath: shown.path, andPath: file.path),
                       Self.logged.withLock({ $0.insert(key).inserted })
                    {
                        report("[Workspace] Different copies of \(key). Showing the copy in \(shown.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent).")
                    }
                } else {
                    chosen[id] = file
                }
            }
            if populated {
                populatedFolders += 1
            }
        }
        if let failure {
            if id != nil || requireComplete || folders.isEmpty {
                throw failure
            }
            report("[Workspace] Some chats could not be listed for \(workspaceID).")
        }
        return (chosen, populatedFolders)
    }
}
