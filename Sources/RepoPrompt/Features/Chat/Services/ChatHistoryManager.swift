import Foundation
import RepoPromptShared
import SwiftUI

/// Error definitions analogous to ChatSessionError:
enum ChatDataError: Error {
    case invalidFilename(String)
    case decodingFailed(Error)
    case loadFailed(Error)
}

/// Lightweight metadata for chat session listing
struct ChatSessionMeta {
    let id: UUID
    let shortID: String
    let composeTabID: UUID?
    let name: String
    let lastModified: Date
    let selectedFilePaths: [String]
    let messageCount: Int
    let oracleGroup: OracleGroupMembership?
    let oracleLaneOutcome: OracleLaneOutcome?
}

/// Failure information for a chat session stub load in a batch.
struct ChatSessionStubLoadFailure {
    let index: Int
    let fileURL: URL
    let message: String
}

/// Ordered result for bounded concurrent chat session stub loading.
struct ChatSessionStubLoadBatchResult {
    let sessions: [ChatSession]
    let failures: [ChatSessionStubLoadFailure]
    let requestedCount: Int

    var loadedCount: Int {
        sessions.count
    }

    var failedCount: Int {
        failures.count
    }
}

enum ChatSessionLookupResult {
    case notFound
    case unique(ChatSession)
    case ambiguous
}

/// Chat history limit options
public enum ChatHistoryLimit: Int, CaseIterable {
    case fifty = 50
    case twoHundred = 200
    case unlimited = -1

    public var displayName: String {
        switch self {
        case .fifty:
            "50 sessions"
        case .twoHundred:
            "200 sessions"
        case .unlimited:
            "No limit"
        }
    }

    public static func from(rawValue: Int) -> ChatHistoryLimit {
        ChatHistoryLimit(rawValue: rawValue) ?? .unlimited
    }
}

#if DEBUG
    private final class ChatWorkspaceRootOverride: @unchecked Sendable {
        private let lock = NSLock()
        private var root: URL?

        func get() -> URL? {
            lock.lock()
            defer { lock.unlock() }
            return root
        }

        func set(_ root: URL?) {
            lock.lock()
            self.root = root?.standardizedFileURL
            lock.unlock()
        }
    }
#endif

/// An actor that reads/writes ChatSessions from each workspace's "Chats" folder.
/// (Refactored to remove Task.detached usage but keep method signatures & behavior identical.)
actor ChatDataService {
    private static func location(for workspace: WorkspaceModel) throws -> WorkspaceSessionLocation {
        try WorkspaceSessionLocation(workspace, root: workspaceRootURL(), family: "Chats")
    }

    private static let fileSaveQueue = DispatchQueue(label: "com.repoprompt.chatDataServiceFileSaveQueue")
    /// Chats that a window deleted, so that no save still waiting brings one back. Only used on `fileSaveQueue`.
    private nonisolated(unsafe) static var deletedChatIDs: Set<UUID> = []

    #if DEBUG
        private static let workspaceRootOverride = ChatWorkspaceRootOverride()
    #endif

    static func defaultWorkspaceRootURL() -> URL {
        MCPFilesystemConstants.identity.applicationSupportRootURL()
            .appendingPathComponent("Workspaces", isDirectory: true)
    }

    private nonisolated static func workspaceRootURL() -> URL {
        #if DEBUG
            if let override = workspaceRootOverride.get() {
                return override
            }
        #endif
        return defaultWorkspaceRootURL()
    }

    func deleteChatSessionFile(_ session: ChatSession, currentWorkspace: @escaping @Sendable () throws -> WorkspaceModel) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            Self.fileSaveQueue.async {
                do {
                    Self.deletedChatIDs.insert(session.id)
                    let workspace = try currentWorkspace()
                    let location = try Self.location(for: workspace)
                    if let error = location.lookupError {
                        throw error
                    }
                    let root = workspace.customStoragePath ?? Self.workspaceRootURL()
                    // A first save can have written the file after this copy was made.
                    guard session.workspaceID == workspace.id,
                          let url = try session.fileURL ?? location.selectedFiles(id: session.id)[session.id],
                          MCPFilesystemPathContainment.resolvesStrictlyInside(url, root: root),
                          try Self.read(url, in: location, stub: true).id == session.id
                    else { throw CocoaError(.fileWriteUnknown) }
                    try FileManager.default.removeItem(at: url)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private typealias HistoryFile = (url: URL, modified: Date?, name: String)

    private nonisolated static func listChatSessionURLs(
        for workspace: WorkspaceModel,
        limit: ChatHistoryLimit = .unlimited,
        runningGroups: Set<UUID> = [],
        preservingChatIDs: Set<UUID> = [],
        requireComplete: Bool = false
    ) async throws -> (location: WorkspaceSessionLocation, files: [HistoryFile]) {
        try await withCheckedThrowingContinuation { continuation in
            fileSaveQueue.async {
                continuation.resume(with: Result {
                    let location = try location(for: workspace)
                    let selection = try location.selection(requireComplete: requireComplete)
                    let files = selection.files.map { id, url -> HistoryFile in
                        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                        return (url, modified, filename(forChatID: id))
                    }.sorted { lhs, rhs in
                        if lhs.modified == rhs.modified {
                            return lhs.url.path < rhs.url.path
                        }
                        guard let left = lhs.modified else { return false }
                        guard let right = rhs.modified else { return true }
                        return left > right
                    }

                    // A combined limit could hide chats recovered under an earlier workspace name.
                    guard selection.populatedFolders == 1, limit != .unlimited, files.count > limit.rawValue else {
                        return (location, files)
                    }
                    return (location, enforceHistoryLimit(
                        limit.rawValue,
                        onNewestFirst: files,
                        runningGroups: runningGroups,
                        preservingChatIDs: preservingChatIDs
                    ))
                })
            }
        }
    }

    private nonisolated static func enforceHistoryLimit(
        _ maximumCount: Int,
        onNewestFirst files: [HistoryFile],
        runningGroups: Set<UUID>,
        preservingChatIDs: Set<UUID>
    ) -> [HistoryFile] {
        // A lane that can't be read, or that lost its group fields to an older build, doesn't say which
        // group it belongs to. Only its siblings do, and they can come after it. So every file is read
        // before any conversation is counted, or such a lane would take a place of its own.
        // A file that can't be read takes no place, because it can be one of several such lanes.
        var groupIDs: [String: String] = [:]
        var unreadableNames: Set<String> = []
        var conflictingGroupIDs: Set<String> = []
        for (url, _, name) in files {
            do {
                guard let group = try oracleGroup(in: url) else { continue }
                let groupID = group.groupID.uuidString
                for laneName in filenames(of: group).union([name]) {
                    guard let otherID = groupIDs.updateValue(groupID, forKey: laneName), otherID != groupID else { continue }
                    // Only one of the two groups can own the chat, and nothing on disk says which.
                    conflictingGroupIDs.formUnion([groupID, otherID])
                    print("⚠️ Old chats of two Oracle groups are kept, because both groups list \(laneName)")
                }
            } catch {
                unreadableNames.insert(name)
            }
        }
        func conversation(of name: String) -> String {
            groupIDs[name] ?? name
        }

        var keptConversations: Set<String> = []
        for (_, _, name) in files where !unreadableNames.contains(name) {
            guard keptConversations.count < maximumCount else { break }
            keptConversations.insert(conversation(of: name))
        }
        keptConversations.formUnion(unreadableNames.map(conversation(of:)))
        keptConversations.formUnion(conflictingGroupIDs)
        // A continuation may not have written its new answers yet. Recheck the limit on the next listing.
        keptConversations.formUnion(runningGroups.map(\.uuidString))

        for id in preservingChatIDs {
            keptConversations.insert(conversation(of: filename(forChatID: id)))
        }
        return files.filter { keptConversations.contains(conversation(of: $0.name)) }
    }

    /// Returns `nil` for a chat without a group, and throws when the file or its membership can't be read.
    private nonisolated static func oracleGroup(in fileURL: URL) throws -> OracleGroupMembership? {
        struct GroupHeader: Decodable {
            let oracleGroup: OracleGroupMembership?
        }
        try WorkspaceStoragePaths.requireProfileLocation(fileURL, within: workspaceRootURL())
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        return try JSONDecoder().decode(GroupHeader.self, from: data).oracleGroup
    }

    private nonisolated static func filenames(of group: OracleGroupMembership) -> Set<String> {
        Set(group.members.map { filename(forChatID: $0.chatID) })
    }

    private nonisolated static func filename(forChatID chatID: UUID) -> String {
        "ChatSession-\(chatID.uuidString).json"
    }

    #if DEBUG
        nonisolated static func test_withFileSavesPaused<T>(_ body: () -> T) -> T {
            fileSaveQueue.suspend()
            defer { fileSaveQueue.resume() }
            return body()
        }

        nonisolated static func test_setWorkspaceRootOverride(_ root: URL?) async {
            await withCheckedContinuation { continuation in
                fileSaveQueue.async {
                    workspaceRootOverride.set(root)
                    continuation.resume()
                }
            }
        }

        nonisolated static func test_workspaceRootURL() -> URL {
            workspaceRootURL()
        }
    #endif

    /// Prepares a retired workspace's Oracle chat copies without changing either storage tree.
    /// Consolidation needs every file in a single folder at each end, including chats outside the display limit.
    nonisolated static func prepareWorkspaceSessionRehome(
        from sourceWorkspace: WorkspaceModel,
        to destinationWorkspace: WorkspaceModel
    ) async throws -> WorkspaceSessionSidecarPreparedBatch? {
        let sourceFolder = try WorkspaceSessionLocation(sourceWorkspace, root: workspaceRootURL(), family: "Chats").consolidationFolder()
        let destinationFolder = try WorkspaceSessionLocation(destinationWorkspace, root: workspaceRootURL(), family: "Chats").consolidationFolder()
        let canonicalWorkspaceID = destinationWorkspace.id
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<WorkspaceSessionSidecarPreparedBatch?, Error>) in
            fileSaveQueue.async {
                do {
                    try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
                        source: sourceFolder,
                        destination: destinationFolder
                    )
                    let prepared = try WorkspaceSessionSidecarMigration.prepareCopies(
                        from: sourceFolder,
                        to: destinationFolder,
                        filenamePrefix: "ChatSession-",
                        canonicalWorkspaceID: canonicalWorkspaceID
                    )
                    continuation.resume(returning: WorkspaceSessionSidecarPreparedBatch(
                        sourceFolder: sourceFolder,
                        destinationFolder: destinationFolder,
                        filenamePrefix: "ChatSession-",
                        copies: prepared
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Commits one already-preflighted Chat batch on the existing serialized file queue.
    nonisolated static func commitWorkspaceSessionRehome(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            fileSaveQueue.async {
                do {
                    try WorkspaceSessionSidecarMigration.commitPreparedBatch(batch)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Lightweight decode helpers

    private struct ChatSessionHeader: Decodable {
        struct StoredMessageHeader: Decodable {
            let id: UUID
        }

        let id: UUID
        let workspaceID: UUID?
        let composeTabID: UUID?
        let agentModeSessionID: UUID?
        let agentModeRunID: UUID?
        let name: String
        let savedAt: Date
        let shortID: String?
        let selectedFilePaths: [String]?
        let selectedPromptIDs: [UUID]?
        let preferredAIModel: String?
        let selectedChatPresetID: UUID?
        let messageCount: Int?
        let messages: [StoredMessageHeader]?
        let oracleGroup: OracleGroupMembership?
        let oracleLaneOutcome: OracleLaneOutcome?
    }

    /// Read the chat history limit setting
    private var chatHistoryLimit: ChatHistoryLimit {
        let rawValue = UserDefaults.standard.integer(forKey: "chatHistoryLimit")
        // Default to 50 sessions if no setting exists
        return rawValue == 0 ? .fifty : ChatHistoryLimit.from(rawValue: rawValue)
    }

    // MARK: - Public API

    /// Merges a chat into its file, which can hold newer changes from another window, and returns the file URL.
    /// With `onlyDetails`, it saves only the name, tab and owner, and leaves a chat without a file to its first save.
    ///
    /// It runs on the caller's actor until the write is queued. A window's saves then stay in the order they were made.
    func saveChatSession(
        _ session: ChatSession,
        for original: WorkspaceModel,
        currentWorkspace: (@Sendable () throws -> WorkspaceModel)? = nil,
        onlyDetails: Bool = false,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> URL {
        guard session.fileURL != nil || !session.isListStub, session.workspaceID == nil || session.workspaceID == original.id else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try await withCheckedThrowingContinuation { continuation in
            Self.fileSaveQueue.async {
                continuation.resume(with: Result {
                    let workspace = try currentWorkspace?() ?? original
                    guard workspace.id == original.id else { throw CocoaError(.fileWriteUnknown) }
                    let location = try Self.location(for: workspace)
                    if let error = location.lookupError {
                        throw error
                    }
                    let name = Self.filename(forChatID: session.id)
                    var folder = location.primary
                    if let source = session.fileURL {
                        guard let match = location.folders.first(where: { $0.appendingPathComponent(name) == source }) else {
                            throw ChatDataError.invalidFilename(source.path)
                        }
                        folder = match
                    }
                    let url = folder.appendingPathComponent(name)
                    let root = Self.workspaceRootURL()
                    try WorkspaceStoragePaths.requireProfileLocation(url, within: root)
                    guard MCPFilesystemPathContainment.resolvesStrictlyInside(url, root: workspace.customStoragePath ?? root) else {
                        throw WorkspaceStorageIsolationError.storageOutsideProfile(url)
                    }
                    if session.fileURL == nil, let existing = try location.selectedFiles(id: session.id)[session.id], existing != url {
                        throw CocoaError(.fileWriteFileExists)
                    }
                    let file = try WorkspaceSessionLocation.entry(url, mode_t(S_IFREG)) == nil ? nil : Self.read(url, in: location)
                    guard file != nil || !onlyDetails else { return url }
                    guard file != nil || !Self.deletedChatIDs.contains(session.id) else { throw CocoaError(.fileNoSuchFile) }
                    if try WorkspaceSessionLocation.entry(folder, mode_t(S_IFDIR)) == nil {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    }
                    var copy = try session.fileRecord.merge(session, into: file, onlyDetails: onlyDetails)
                    copy.workspaceID = workspace.id
                    copy.fileURL = url
                    copy.messageCount = nil
                    if copy != file {
                        // Chats that are loaded again take their time from here, so only a question, an answer or the end of a
                        // group's turn moves it. A deletion doesn't, even if it takes back the end of a turn. A chat without a
                        // file keeps its own time.
                        let endsTurn = copy.oracleLaneOutcome != nil && copy.oracleLaneOutcome != file?.oracleLaneOutcome
                        if let file, endsTurn || copy.messages.movesChat(from: file.messages) {
                            copy.savedAt = Date()
                        }
                        try JSONEncoder().encode(copy).write(to: url, options: .atomic)
                    }
                    session.fileRecord.update(from: session, includingMessages: !onlyDetails)
                    return url
                })
            }
        }
    }

    func loadChatSession(id: UUID, for workspace: WorkspaceModel, source: URL? = nil, stub: Bool = false) throws -> ChatSession {
        let location = try Self.location(for: workspace)
        guard let url = try source ?? location.selectedFiles(id: id)[id] else { throw CocoaError(.fileReadNoSuchFile) }
        guard url.lastPathComponent == Self.filename(forChatID: id) else { throw ChatDataError.invalidFilename(url.path) }
        return try Self.read(url, in: location, stub: stub)
    }

    func loadChatSession(from fileURL: URL, for workspace: WorkspaceModel) throws -> ChatSession {
        try Self.read(fileURL, in: Self.location(for: workspace))
    }

    private enum ChatSessionStubLoadOutcome {
        case success(index: Int, session: ChatSession)
        case failure(index: Int, fileURL: URL, message: String)
    }

    #if DEBUG
        func loadChatSession(from fileURL: URL) throws -> ChatSession {
            try Self.read(fileURL, in: nil)
        }

        /// Load a lightweight `ChatSession` suitable for session lists without decoding full message text.
        func loadChatSessionStub(from fileURL: URL) throws -> ChatSession {
            try Self.read(fileURL, in: nil, stub: true)
        }
    #endif

    /// Load multiple lightweight `ChatSession` stubs with bounded concurrency, preserving input order.
    nonisolated func loadChatSessionStubs(
        from files: [URL],
        for workspace: WorkspaceModel,
        maxConcurrent: Int
    ) async -> ChatSessionStubLoadBatchResult {
        guard !files.isEmpty else {
            return ChatSessionStubLoadBatchResult(sessions: [], failures: [], requestedCount: 0)
        }

        let location = Result { try Self.location(for: workspace) }
        let effectiveLimit = min(max(1, maxConcurrent), files.count)
        var outcomes = [ChatSessionStubLoadOutcome?](repeating: nil, count: files.count)
        var nextIndexToSchedule = 0

        await withTaskGroup(of: ChatSessionStubLoadOutcome.self) { group in
            func schedule(_ index: Int) {
                let fileURL = files[index]
                group.addTask {
                    do {
                        let session = try Self.read(fileURL, in: location.get(), stub: true)
                        return .success(index: index, session: session)
                    } catch {
                        return .failure(index: index, fileURL: fileURL, message: String(describing: error))
                    }
                }
            }

            while nextIndexToSchedule < effectiveLimit {
                schedule(nextIndexToSchedule)
                nextIndexToSchedule += 1
            }

            while let outcome = await group.next() {
                switch outcome {
                case let .success(index, _), let .failure(index, _, _):
                    outcomes[index] = outcome
                }

                if nextIndexToSchedule < files.count {
                    schedule(nextIndexToSchedule)
                    nextIndexToSchedule += 1
                }
            }
        }

        var sessions: [ChatSession] = []
        var failures: [ChatSessionStubLoadFailure] = []
        sessions.reserveCapacity(files.count)
        failures.reserveCapacity(files.count)

        for outcome in outcomes {
            guard let outcome else { continue }
            switch outcome {
            case let .success(_, session):
                sessions.append(session)
            case let .failure(index, fileURL, message):
                failures.append(ChatSessionStubLoadFailure(index: index, fileURL: fileURL, message: message))
            }
        }

        return ChatSessionStubLoadBatchResult(
            sessions: sessions,
            failures: failures,
            requestedCount: files.count
        )
    }

    private static func read(_ fileURL: URL, in location: WorkspaceSessionLocation?, stub: Bool = false) throws -> ChatSession {
        try WorkspaceStoragePaths.requireProfileLocation(fileURL, within: workspaceRootURL())
        if let location, !location.folders.contains(fileURL.deletingLastPathComponent()) {
            throw location.lookupError ?? ChatDataError.invalidFilename(fileURL.path)
        }
        try WorkspaceSessionLocation.entry(fileURL, mode_t(S_IFREG))
        do {
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            var session = try stub ? decodeStub(data) : JSONDecoder().decode(ChatSession.self, from: data)
            guard fileURL.lastPathComponent == filename(forChatID: session.id) else { throw ChatDataError.invalidFilename(fileURL.path) }
            if let location {
                if session.workspaceID == nil, session.oracleGroup == nil, session.oracleLaneOutcome == nil {
                    session.workspaceID = location.workspaceID
                }
                guard session.workspaceID == location.workspaceID else { throw CocoaError(.fileReadCorruptFile) }
            }
            session.fileURL = fileURL
            session.fileRecord.update(from: session, includingMessages: !stub)
            return session
        } catch {
            throw ChatDataError.loadFailed(error)
        }
    }

    private static func decodeStub(_ data: Data) throws -> ChatSession {
        let header = try JSONDecoder().decode(ChatSessionHeader.self, from: data)
        let count = header.messages?.count ?? header.messageCount ?? 0

        let shortID = header.shortID ?? ChatSession.makeShortID(name: header.name, uuid: header.id)

        return ChatSession(
            id: header.id,
            workspaceID: header.workspaceID,
            composeTabID: header.composeTabID,
            agentModeSessionID: header.agentModeSessionID,
            agentModeRunID: header.agentModeRunID,
            name: header.name,
            savedAt: header.savedAt,
            messages: [],
            selectedFilePaths: header.selectedFilePaths ?? [],
            selectedPromptIDs: header.selectedPromptIDs ?? [],
            preferredAIModel: header.preferredAIModel,
            selectedChatPresetID: header.selectedChatPresetID,
            messageCount: count,
            shortID: shortID,
            oracleGroup: header.oracleGroup,
            oracleLaneOutcome: header.oracleLaneOutcome
        )
    }

    /// Returns the workspace's visible conversations, newest first.
    func listChatSessions(for workspace: WorkspaceModel) async throws -> [URL] {
        let tabs = workspace.composeTabs + workspace.stashedTabs.map(\.tab)
        let runningGroups = await OracleViewModel.runningOracleGroupIDs
        return try await Self.listChatSessionURLs(
            for: workspace,
            limit: chatHistoryLimit,
            runningGroups: runningGroups,
            preservingChatIDs: Set(tabs.compactMap(\.activeChatSessionID))
        ).files.map(\.url)
    }

    /// Get metadata for recent chat sessions without loading full content
    func recentSessions(
        for workspace: WorkspaceModel,
        limit: Int = 10,
        composeTabID: UUID? = nil
    ) async throws -> [ChatSessionMeta] {
        let clampedLimit = max(limit, 0)
        guard clampedLimit > 0 else { return [] }
        let (location, files) = try await Self.listChatSessionURLs(for: workspace)

        var metadataList: [ChatSessionMeta] = []
        metadataList.reserveCapacity(clampedLimit)

        for (fileURL, modified, _) in files {
            do {
                let session = try Self.read(fileURL, in: location, stub: true)
                if let composeTabID, session.composeTabID != composeTabID {
                    continue
                }

                let meta = ChatSessionMeta(
                    id: session.id,
                    shortID: session.shortID,
                    composeTabID: session.composeTabID,
                    name: session.name,
                    lastModified: modified ?? session.savedAt,
                    selectedFilePaths: session.selectedFilePaths,
                    messageCount: session.effectiveMessageCount,
                    oracleGroup: session.oracleGroup,
                    oracleLaneOutcome: session.oracleLaneOutcome
                )
                metadataList.append(meta)

                if metadataList.count >= clampedLimit {
                    break
                }
            } catch {
                // Skip files that can't be loaded
                continue
            }
        }

        return metadataList
    }

    /// Find a specific chat session by UUID or short ID without mutating OracleViewModel state.
    func findSession(
        for workspace: WorkspaceModel,
        id rawID: String,
        composeTabID: UUID? = nil
    ) async throws -> ChatSession? {
        switch try await findSessionResult(for: workspace, id: rawID, composeTabID: composeTabID) {
        case .notFound, .ambiguous:
            nil
        case let .unique(session):
            session
        }
    }

    func findSessionResult(
        for workspace: WorkspaceModel,
        id rawID: String,
        composeTabID: UUID? = nil,
        stub: Bool = false
    ) async throws -> ChatSessionLookupResult {
        let trimmedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return .notFound }

        let targetUUID = UUID(uuidString: trimmedID)
        if let targetUUID {
            let location = try Self.location(for: workspace)
            guard let url = try location.selectedFiles(id: targetUUID)[targetUUID] else { return .notFound }
            let session = try Self.read(url, in: location)
            guard composeTabID == nil || session.composeTabID == composeTabID else { return .notFound }
            return .unique(session)
        }
        let (location, files) = try await Self.listChatSessionURLs(for: workspace, requireComplete: true)
        var matchingFileURL: URL?

        for (fileURL, _, _) in files {
            do {
                let stub = try Self.read(fileURL, in: location, stub: true)
                if let composeTabID, stub.composeTabID != composeTabID {
                    continue
                }
                guard stub.shortID == trimmedID else { continue }
                guard matchingFileURL == nil else { return .ambiguous }
                matchingFileURL = fileURL
            } catch {
                continue
            }
        }

        guard let matchingFileURL else { return .notFound }
        let session = try Self.read(matchingFileURL, in: location, stub: stub)
        guard session.shortID == trimmedID, composeTabID == nil || session.composeTabID == composeTabID else { return .notFound }
        return .unique(session)
    }

    /// Load the most recent chat session, optionally restricted to a specific compose tab.
    func mostRecentSession(
        for workspace: WorkspaceModel,
        composeTabID: UUID? = nil
    ) async throws -> ChatSession? {
        let (location, files) = try await Self.listChatSessionURLs(for: workspace)

        for (fileURL, _, _) in files {
            do {
                let stub = try Self.read(fileURL, in: location, stub: true)
                if let composeTabID, stub.composeTabID != composeTabID {
                    continue
                }
                let session = try Self.read(fileURL, in: location)
                if composeTabID == nil || session.composeTabID == composeTabID {
                    return session
                }
            } catch {
                continue
            }
        }

        return nil
    }
}
