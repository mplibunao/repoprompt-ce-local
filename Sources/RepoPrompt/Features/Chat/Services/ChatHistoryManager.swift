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

    private nonisolated static func listChatSessionURLs(
        in folder: URL,
        limit: ChatHistoryLimit,
        runningGroups: Set<UUID>
    ) async throws -> [URL] {
        let maximumCount = limit == .unlimited ? nil : limit.rawValue
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[URL], Error>) in
            fileSaveQueue.async {
                do {
                    let contents = try FileManager.default.contentsOfDirectory(
                        at: folder,
                        includingPropertiesForKeys: [.contentModificationDateKey],
                        options: [.skipsHiddenFiles]
                    )
                    let sortedFiles = contents.filter {
                        $0.pathExtension.lowercased() == "json"
                            && $0.lastPathComponent.hasPrefix("ChatSession-")
                    }.sorted { lhs, rhs in
                        let lhsDate = (try? lhs.resourceValues(
                            forKeys: [.contentModificationDateKey]
                        ))?.contentModificationDate ?? .distantPast
                        let rhsDate = (try? rhs.resourceValues(
                            forKeys: [.contentModificationDateKey]
                        ))?.contentModificationDate ?? .distantPast
                        return lhsDate > rhsDate
                    }

                    guard let maximumCount, sortedFiles.count > maximumCount else {
                        continuation.resume(returning: sortedFiles)
                        return
                    }
                    continuation.resume(returning: enforceHistoryLimit(
                        maximumCount,
                        onNewestFirst: sortedFiles,
                        runningGroups: runningGroups
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Keeps the newest `maximumCount` conversations, deletes the other files and returns the files that
    /// are left, newest first. There can be more of them than `maximumCount`, because a group is one
    /// conversation, a deletion can fail, and two kinds of files are never deleted: files that can't be
    /// read, and the files of groups that claim the same chat.
    /// Call it on `fileSaveQueue`, so that no chat is saved between reading the files and deleting them.
    private nonisolated static func enforceHistoryLimit(
        _ maximumCount: Int,
        onNewestFirst files: [URL],
        runningGroups: Set<UUID>
    ) -> [URL] {
        // A lane that can't be read, or that lost its group fields to an older build, doesn't say which
        // group it belongs to. Only its siblings do, and they can come after it. So every file is read
        // before any conversation is counted, or such a lane would take a place of its own.
        // A file that can't be read takes no place, because it can be one of several such lanes.
        var groupIDs: [String: String] = [:]
        var unreadableNames: Set<String> = []
        var conflictingGroupIDs: Set<String> = []
        for url in files {
            let name = url.lastPathComponent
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
        for name in files.map(\.lastPathComponent) where !unreadableNames.contains(name) {
            guard keptConversations.count < maximumCount else { break }
            keptConversations.insert(conversation(of: name))
        }
        keptConversations.formUnion(unreadableNames.map(conversation(of:)))
        keptConversations.formUnion(conflictingGroupIDs)
        // A continuation may not have written its new answers yet. Recheck the limit on the next listing.
        keptConversations.formUnion(runningGroups.map(\.uuidString))

        var remainingFiles: [URL] = []
        for url in files {
            let name = url.lastPathComponent
            if !keptConversations.contains(conversation(of: name)) {
                do {
                    try FileManager.default.removeItem(at: url)
                    continue
                } catch {
                    // The rest of the group stays with the file that couldn't be deleted.
                    keptConversations.insert(conversation(of: name))
                    print("⚠️ Failed to delete old chat \(name): \(error)")
                }
            }
            remainingFiles.append(url)
        }
        return remainingFiles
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
    /// This deliberately enumerates the directory directly: `listChatSessions` enforces the user's
    /// history limit and may delete old files, which must never happen during consolidation.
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

    /// Returns a list of "ChatSession-xxx.json" files in the workspace’s Chats folder, sorted by mod date desc.
    func listChatSessions(for workspace: WorkspaceModel) async throws -> [URL] {
        let chatsFolder = try ensureChatsFolder(for: workspace)
        let runningGroups = await OracleViewModel.runningOracleGroupIDs
        return try await Self.listChatSessionURLs(
            in: chatsFolder,
            limit: chatHistoryLimit,
            runningGroups: runningGroups
        )
    }

    /// Get metadata for recent chat sessions without loading full content
    func recentSessions(
        for workspace: WorkspaceModel,
        limit: Int = 10,
        composeTabID: UUID? = nil
    ) async throws -> [ChatSessionMeta] {
        let files = try await listChatSessions(for: workspace)
        let clampedLimit = max(limit, 0)
        guard clampedLimit > 0 else { return [] }

        var metadataList: [ChatSessionMeta] = []
        metadataList.reserveCapacity(clampedLimit)

        for fileURL in files {
            do {
                let session = try await loadChatSessionStub(from: fileURL)
                if let composeTabID, session.composeTabID != composeTabID {
                    continue
                }

                let lastModified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? session.savedAt
                let meta = ChatSessionMeta(
                    id: session.id,
                    shortID: session.shortID,
                    composeTabID: session.composeTabID,
                    name: session.name,
                    lastModified: lastModified,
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
        // An explicit lookup can still fail. It must not prune the conversation before checking it.
        let files = try await Self.listChatSessionURLs(
            in: ensureChatsFolder(for: workspace), limit: .unlimited, runningGroups: []
        )
        var matchingFileURL: URL?

        for fileURL in files {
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
        let files = try await listChatSessions(for: workspace)

        for fileURL in files {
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
