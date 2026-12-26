import Foundation
import SwiftUI

/// Error definitions analogous to ChatSessionError:
enum ChatDataError: Error {
    case invalidFilename(String)
    case decodingFailed(Error)
    case loadFailed(Error)
    case saveFailed(Error)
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
    /// The JSON decoder we'll use
    private let decoder = JSONDecoder()

    init() {
        // Customize encoder/decoder if desired (dates, etc.)
    }

    private static let fileSaveQueue = DispatchQueue(label: "com.repoprompt.chatDataServiceFileSaveQueue")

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

    private nonisolated static func removeItem(at url: URL) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            fileSaveQueue.async {
                do {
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
    ) async throws -> [HistoryFile] {
        try await withCheckedThrowingContinuation { continuation in
            fileSaveQueue.async {
                continuation.resume(with: Result {
                    let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL(), family: "Chats")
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
                        return files
                    }
                    return enforceHistoryLimit(
                        limit.rawValue,
                        onNewestFirst: files,
                        runningGroups: runningGroups,
                        preservingChatIDs: preservingChatIDs
                    )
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

    /// Save a ChatSession for a given workspace, returning the file URL on success.
    /// Performs file I/O inline (still off the main thread due to actor isolation).
    func saveChatSession(
        _ session: ChatSession,
        for workspace: WorkspaceModel
    ) async throws -> URL {
        // 1) Get "Chats" folder
        let chatsFolder = try ensureChatsFolder(for: workspace)

        // 2) Build file URL
        let fileURL = chatsFolder.appendingPathComponent(Self.filename(forChatID: session.id))
        try WorkspaceStoragePaths.requireProfileLocation(fileURL, within: Self.workspaceRootURL())

        // 3) Update session with file path & timestamp and capture it as a constant copy
        var sessionToSave = session
        sessionToSave.fileURL = fileURL
        sessionToSave.savedAt = Date()
        let sessionCopy = sessionToSave // constant copy to capture in the closure

        // 4) Encode & write using a fresh encoder inside the shared static queue
        return try await withCheckedThrowingContinuation { continuation in
            Self.fileSaveQueue.async {
                do {
                    let freshEncoder = JSONEncoder() // Use a fresh encoder
                    let data = try freshEncoder.encode(sessionCopy)
                    try data.write(to: fileURL, options: .atomic)
                    continuation.resume(returning: fileURL)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func loadChatSession(id: UUID, for workspace: WorkspaceModel) async throws -> ChatSession {
        let url = try Self.chatsFolderURL(for: workspace).appendingPathComponent(Self.filename(forChatID: id))
        return try await loadChatSession(from: url)
    }

    /// Load a current ChatSession from disk.
    func loadChatSession(
        from fileURL: URL
    ) async throws -> ChatSession {
        let filename = fileURL.lastPathComponent
        guard filename.hasPrefix("ChatSession-"), filename.hasSuffix(".json") else {
            throw ChatDataError.invalidFilename(filename)
        }
        try WorkspaceStoragePaths.requireProfileLocation(fileURL, within: Self.workspaceRootURL())

        do {
            // Use memory-mapped reads to reduce peak memory pressure for large sessions
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            var session = try decoder.decode(ChatSession.self, from: data)
            session.fileURL = fileURL
            return session
        } catch {
            throw ChatDataError.loadFailed(error)
        }
    }

    private enum ChatSessionStubLoadOutcome {
        case success(index: Int, session: ChatSession)
        case failure(index: Int, fileURL: URL, message: String)
    }

    /// Load a lightweight `ChatSession` suitable for session lists without decoding full message text.
    func loadChatSessionStub(from fileURL: URL) async throws -> ChatSession {
        try Self.loadChatSessionStubFromDisk(from: fileURL)
    }

    /// Load multiple lightweight `ChatSession` stubs with bounded concurrency, preserving input order.
    nonisolated func loadChatSessionStubs(
        from files: [URL],
        maxConcurrent: Int
    ) async -> ChatSessionStubLoadBatchResult {
        guard !files.isEmpty else {
            return ChatSessionStubLoadBatchResult(sessions: [], failures: [], requestedCount: 0)
        }

        let effectiveLimit = min(max(1, maxConcurrent), files.count)
        var outcomes = [ChatSessionStubLoadOutcome?](repeating: nil, count: files.count)
        var nextIndexToSchedule = 0

        await withTaskGroup(of: ChatSessionStubLoadOutcome.self) { group in
            func schedule(_ index: Int) {
                let fileURL = files[index]
                group.addTask {
                    do {
                        let session = try Self.loadChatSessionStubFromDisk(from: fileURL)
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

    private nonisolated static func loadChatSessionStubFromDisk(from fileURL: URL) throws -> ChatSession {
        let filename = fileURL.lastPathComponent
        guard filename.hasPrefix("ChatSession-"), filename.hasSuffix(".json") else {
            throw ChatDataError.invalidFilename(filename)
        }
        try WorkspaceStoragePaths.requireProfileLocation(fileURL, within: workspaceRootURL())

        do {
            // Use memory-mapped reads to reduce peak memory pressure when listing many sessions
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            let header = try JSONDecoder().decode(ChatSessionHeader.self, from: data)
            let count = header.messageCount ?? header.messages?.count ?? 0

            let shortID = header.shortID ?? ChatSession.makeShortID(name: header.name, uuid: header.id)

            return ChatSession(
                id: header.id,
                workspaceID: header.workspaceID,
                composeTabID: header.composeTabID,
                agentModeSessionID: header.agentModeSessionID,
                agentModeRunID: header.agentModeRunID,
                name: header.name,
                savedAt: header.savedAt,
                fileURL: fileURL,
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
        } catch {
            throw ChatDataError.loadFailed(error)
        }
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
        ).map(\.url)
    }

    /// Get metadata for recent chat sessions without loading full content
    func recentSessions(
        for workspace: WorkspaceModel,
        limit: Int = 10,
        composeTabID: UUID? = nil
    ) async throws -> [ChatSessionMeta] {
        let clampedLimit = max(limit, 0)
        guard clampedLimit > 0 else { return [] }
        let files = try await Self.listChatSessionURLs(for: workspace)

        var metadataList: [ChatSessionMeta] = []
        metadataList.reserveCapacity(clampedLimit)

        for (fileURL, modified, _) in files {
            do {
                let session = try await loadChatSessionStub(from: fileURL)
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
                    oracleGroup: session.oracleGroup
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
        composeTabID: UUID? = nil
    ) async throws -> ChatSessionLookupResult {
        let trimmedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return .notFound }

        let targetUUID = UUID(uuidString: trimmedID)
        let files = try await Self.listChatSessionURLs(for: workspace, requireComplete: true)
        var matchingFileURL: URL?

        for (fileURL, _, _) in files {
            do {
                let stub = try await loadChatSessionStub(from: fileURL)
                if let composeTabID, stub.composeTabID != composeTabID {
                    continue
                }
                let matchesID = if let targetUUID {
                    stub.id == targetUUID
                } else {
                    stub.shortID == trimmedID
                }
                guard matchesID else { continue }
                guard matchingFileURL == nil else { return .ambiguous }
                matchingFileURL = fileURL
            } catch {
                continue
            }
        }

        guard let matchingFileURL else { return .notFound }
        return try await .unique(loadChatSession(from: matchingFileURL))
    }

    /// Load the most recent chat session, optionally restricted to a specific compose tab.
    func mostRecentSession(
        for workspace: WorkspaceModel,
        composeTabID: UUID? = nil
    ) async throws -> ChatSession? {
        let files = try await Self.listChatSessionURLs(for: workspace)

        for (fileURL, _, _) in files {
            do {
                let stub = try await loadChatSessionStub(from: fileURL)
                if let composeTabID, stub.composeTabID != composeTabID {
                    continue
                }
                return try await loadChatSession(from: fileURL)
            } catch {
                continue
            }
        }

        return nil
    }

    /// Delete a particular chat session file.
    func deleteChatSessionFile(_ fileURL: URL) async throws {
        try WorkspaceStoragePaths.requireProfileLocation(fileURL, within: Self.workspaceRootURL())
        try await Self.removeItem(at: fileURL)
    }

    // MARK: - Folder Helpers

    /// Creates (if needed) and returns the "Chats" subfolder for the given workspace.
    /// Uses workspace.customStoragePath if set, else the default ~Library location.
    private func ensureChatsFolder(for workspace: WorkspaceModel) throws -> URL {
        let chatsFolder = try Self.chatsFolderURL(for: workspace)
        if !FileManager.default.fileExists(atPath: chatsFolder.path) {
            try FileManager.default.createDirectory(at: chatsFolder, withIntermediateDirectories: true)
        }
        return chatsFolder
    }

    private nonisolated static func chatsFolderURL(for workspace: WorkspaceModel) throws -> URL {
        try WorkspaceSessionSidecarMigration.sessionFolder(
            named: "Chats",
            for: workspace,
            root: workspaceRootURL()
        )
    }
}
