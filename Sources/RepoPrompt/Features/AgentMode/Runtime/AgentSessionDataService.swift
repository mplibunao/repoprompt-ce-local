import Foundation

// MARK: - Agent Session Data Error

enum AgentSessionDataError: LocalizedError {
    case invalidFilename(String)
    case decodingFailed(Error)
    case loadFailed(Error)
    case saveFailed(Error)
    case sessionDeleted(UUID)
    case noActiveWorkspace

    var errorDescription: String? {
        guard case .sessionDeleted = self else { return nil }
        return "The chat's file was deleted, or another copy has replaced it."
    }
}

// MARK: - Agent Session Metadata

/// Lightweight metadata for agent session listing
struct AgentSessionMeta {
    let id: UUID
    let composeTabID: UUID?
    let name: String
    let lastModified: Date
    let itemCount: Int
    let agentKind: String?
    let agentModel: String?
    let lastRunState: String?
    let acpModelParameterSelections: [ACPModelParameterSelection]
    let parentSessionID: UUID?
    let isMCPOriginated: Bool
    let worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary]
    let activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary]
}

private actor AgentSessionDiskWriter {
    private struct PendingWrite {
        var nextWrite: (data: Data, validate: @Sendable () throws -> Void)?
        var isWriting: Bool
        var waiters: [CheckedContinuation<Void, Error>]
    }

    private var pendingByURL: [URL: PendingWrite] = [:]
    private var idleWaitersByURL: [URL: [CheckedContinuation<Void, Never>]] = [:]

    #if DEBUG
        private var beforeWriteHook: (@Sendable (URL) async -> Void)?
    #endif

    func enqueueAndWait(data: Data, url: URL, validate: @escaping @Sendable () throws -> Void) async throws {
        let url = url.standardizedFileURL
        try await withCheckedThrowingContinuation { continuation in
            var pending = pendingByURL[url] ?? PendingWrite(
                nextWrite: nil,
                isWriting: false,
                waiters: []
            )
            pending.nextWrite = (data, validate)
            pending.waiters.append(continuation)
            let shouldStartWriter = !pending.isWriting
            pending.isWriting = true
            pendingByURL[url] = pending
            if shouldStartWriter {
                Task { await self.drainWrites(for: url) }
            }
        }
    }

    func waitUntilIdle(for url: URL) async {
        let url = url.standardizedFileURL
        guard pendingByURL[url] != nil else { return }
        await withCheckedContinuation { continuation in
            idleWaitersByURL[url, default: []].append(continuation)
        }
    }

    /// Validates and conditionally commits one prepared rehome batch without suspending the actor.
    /// A normal write already queued or in flight for any destination makes the batch fail closed.
    func commitPreparedWorkspaceSessionSidecarBatch(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) throws {
        let sourceFolder = batch.sourceFolder.standardizedFileURL
        if let pendingSourceURL = pendingByURL.keys.first(where: { url in
            let url = url.standardizedFileURL
            return url.deletingLastPathComponent() == sourceFolder
                && url.lastPathComponent.hasPrefix(batch.filenamePrefix)
                && url.pathExtension.lowercased() == "json"
        }) {
            throw WorkspaceSessionSidecarMigrationError.sourceWriteInProgress(pendingSourceURL)
        }
        for copy in batch.copies {
            let destinationURL = copy.destinationURL.standardizedFileURL
            guard pendingByURL[destinationURL] == nil else {
                throw WorkspaceSessionSidecarMigrationError.destinationWriteInProgress(destinationURL)
            }
        }
        try WorkspaceSessionSidecarMigration.commitPreparedBatch(batch)
    }

    /// Withdraws a committed batch on the same serialized boundary that published it, so a normal
    /// save cannot interleave between the two.
    func rollbackPreparedWorkspaceSessionSidecarBatch(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) -> [URL] {
        WorkspaceSessionSidecarMigration.rollbackPreparedBatch(batch)
    }

    #if DEBUG
        func test_setBeforeWriteHook(_ hook: (@Sendable (URL) async -> Void)?) {
            beforeWriteHook = hook
        }
    #endif

    private func drainWrites(for url: URL) async {
        var lastError: Error?
        while true {
            guard var pending = pendingByURL[url] else { return }
            guard let (data, validate) = pending.nextWrite else {
                pending.isWriting = false
                let waiters = pending.waiters
                pendingByURL.removeValue(forKey: url)
                for waiter in waiters {
                    if let lastError {
                        waiter.resume(throwing: lastError)
                    } else {
                        waiter.resume(returning: ())
                    }
                }
                let idleWaiters = idleWaitersByURL.removeValue(forKey: url) ?? []
                for waiter in idleWaiters {
                    waiter.resume()
                }
                return
            }
            pending.nextWrite = nil
            pendingByURL[url] = pending

            #if DEBUG
                if let beforeWriteHook {
                    await beforeWriteHook(url)
                }
            #endif

            let writeResult: Result<Void, Error> = await Task.detached(priority: .utility) {
                do {
                    try validate()
                    try data.write(to: url, options: .atomic)
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }.value

            switch writeResult {
            case .success:
                lastError = nil
            case let .failure(error):
                lastError = error
            }
        }
    }
}

// MARK: - Agent Session Data Service

/// An actor that reads/writes AgentSessions from each workspace's "AgentSessions" folder.
actor AgentSessionDataService {
    static let shared = AgentSessionDataService()

    static func defaultWorkspaceRootURL() -> URL {
        MCPFilesystemConstants.identity.applicationSupportRootURL()
            .appendingPathComponent("Workspaces", isDirectory: true)
    }

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let diskWriter = AgentSessionDiskWriter()
    private let reportListingIssue: @Sendable (String) -> Void
    private static let sidebarStreamMetadataIndexReconciliationDelaySeconds: TimeInterval = 2.0

    private struct MetadataIndexReconciliationTaskState {
        let id: UUID
        let task: Task<Void, Never>
        let delaySeconds: TimeInterval
    }

    private var metadataIndexCacheByFolder: [URL: AgentSessionMetadataIndex] = [:]
    private var deletedSessionFileURLs: Set<URL> = []
    #if DEBUG
        private var deletionTombstoneWaitersByURL: [URL: [CheckedContinuation<Void, Never>]] = [:]
        private var workspaceRootOverrideForTesting: URL?
    #endif
    private var metadataIndexReconciliationTasksByFolder: [URL: MetadataIndexReconciliationTaskState] = [:]
    private var metadataIndexReconciledThisProcess: Set<URL> = []

    init(reportListingIssue: @escaping @Sendable (String) -> Void = { print($0) }) {
        self.reportListingIssue = reportListingIssue
    }

    enum FastMetadataRecordsSource: String {
        case memoryIndex
        case diskIndex
    }

    struct FastMetadataRecordsResult {
        let records: [AgentSessionMetadataRecord]
        let source: FastMetadataRecordsSource
    }

    // MARK: - Lightweight decode helpers

    /// Decodes to nil instead of failing, so one malformed value doesn't fail the header of a valid file.
    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    private struct AgentSessionHeader: Decodable {
        let id: UUID
        let serializationVersion: Int?
        let workspaceID: UUID?
        let composeTabID: UUID?
        let name: String
        let savedAt: Date
        let itemCount: Int?
        let transcriptProjectionCounts: AgentTranscriptProjectionCounts?
        let lastUserMessageAt: Date?
        let agentKind: String?
        let agentModel: String?
        let agentReasoningEffort: String?
        let acpModelParameterSelections: [ACPModelParameterSelection]?
        let lastRunState: String?
        let providerSessionID: String?
        let providerCleanupHandle: ProviderConversationCleanupHandle?
        let autoEditEnabled: Bool
        let codexConversationID: String?
        let codexRolloutPath: String?
        let codexModel: String?
        let codexReasoningEffort: String?
        let codexContextWindow: Int?
        let codexLastTotalTokens: Int?
        let codexTotalTotalTokens: Int?
        let codexMcpSessionKey: String?
        let contextWindowCapacity: Lenient<AgentContextWindowCapacity>?
        let unsentMessage: Lenient<AgentUnsentMessage>?
        let parentSessionID: UUID?
        let worktreeBindings: [AgentSessionWorktreeBinding]?
        let worktreeMergeOperations: [AgentSessionWorktreeMergeOperation]?
        let pendingHandoffPayload: String?
        let pendingHandoffCreatedAt: Date?
        let pendingHandoffSourceItemID: UUID?
        let pendingHandoffDefersProviderLockUntilSend: Bool?
        let isMCPOriginated: Bool?
    }

    private func computeLastUserMessageAt(in items: [AgentChatItemPersist]) -> Date? {
        AgentTranscriptIO.lastUserInteractionDate(in: items.map { $0.toItem() })
    }

    private func computeLastUserMessageAt(in transcript: AgentTranscript) -> Date? {
        AgentTranscriptIO.lastUserInteractionDate(in: transcript)
    }

    private func computeProjectionCounts(in transcript: AgentTranscript) -> AgentTranscriptProjectionCounts {
        AgentTranscriptProjectionBuilder.projectionCounts(for: transcript)
    }

    enum SavePreparation {
        case canonicalize
        case alreadyCanonicalTranscript
    }

    private struct PreparedSessionMetadata {
        let itemCount: Int?
        let transcriptProjectionCounts: AgentTranscriptProjectionCounts?
        let lastUserMessageAt: Date?
    }

    private func preparedSessionMetadata(
        transcript: AgentTranscript?,
        workingItems: [AgentChatItem],
        existingItemCount: Int?,
        existingProjectionCounts: AgentTranscriptProjectionCounts?,
        existingLastUserMessageAt: Date?,
        trustedCanonicalItemCount: Int? = nil,
        preserveProvidedValues: Bool
    ) -> PreparedSessionMetadata {
        if let transcript {
            let computedProjectionCounts = computeProjectionCounts(in: transcript)
            return PreparedSessionMetadata(
                itemCount: trustedCanonicalItemCount ?? computedProjectionCounts.canonicalVisibleRowCount,
                transcriptProjectionCounts: computedProjectionCounts,
                lastUserMessageAt: preserveProvidedValues ? (existingLastUserMessageAt ?? computeLastUserMessageAt(in: transcript)) : computeLastUserMessageAt(in: transcript)
            )
        }
        guard !workingItems.isEmpty else {
            return PreparedSessionMetadata(
                itemCount: preserveProvidedValues ? existingItemCount : nil,
                transcriptProjectionCounts: preserveProvidedValues ? existingProjectionCounts : nil,
                lastUserMessageAt: preserveProvidedValues ? existingLastUserMessageAt : nil
            )
        }
        let fallbackItemCount = preserveProvidedValues ? (existingItemCount ?? workingItems.count) : workingItems.count
        let fallbackProjectionCounts = preserveProvidedValues
            ? (existingProjectionCounts ?? .init(
                canonicalVisibleRowCount: fallbackItemCount,
                defaultPresentedRowCount: fallbackItemCount
            ))
            : .init(
                canonicalVisibleRowCount: fallbackItemCount,
                defaultPresentedRowCount: fallbackItemCount
            )
        return PreparedSessionMetadata(
            itemCount: fallbackItemCount,
            transcriptProjectionCounts: fallbackProjectionCounts,
            lastUserMessageAt: preserveProvidedValues ? (existingLastUserMessageAt ?? AgentTranscriptIO.lastUserInteractionDate(in: workingItems)) : AgentTranscriptIO.lastUserInteractionDate(in: workingItems)
        )
    }

    private func sessionPreparedForStorage(
        _ session: AgentSession,
        fileURL: URL? = nil,
        savedAt: Date? = nil,
        preparation: SavePreparation = .canonicalize,
        trustedCanonicalItemCount: Int? = nil
    ) -> AgentSession {
        var stored = session
        let lastRunState = stored.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))
        var workingItemsCache: [AgentChatItem]?
        func workingItems() -> [AgentChatItem] {
            if let workingItemsCache {
                return workingItemsCache
            }
            let items = stored.items.map { $0.toItem() }
            workingItemsCache = items
            return items
        }

        switch preparation {
        case .alreadyCanonicalTranscript:
            if stored.transcript == nil {
                let canonicalWorkingItems = workingItems()
                if !canonicalWorkingItems.isEmpty {
                    let nextSequenceIndex = max((canonicalWorkingItems.map(\.sequenceIndex).max() ?? -1) + 1, 0)
                    stored.transcript = AgentTranscriptIO.buildTranscript(
                        from: canonicalWorkingItems,
                        terminalState: lastRunState,
                        nextSequenceIndex: nextSequenceIndex,
                        policy: .canonical
                    )
                }
            }
            if let transcript = stored.transcript {
                stored.transcript = AgentTranscriptIO.persistedTranscript(transcript)
            }
        case .canonicalize:
            if stored.transcript == nil {
                let canonicalWorkingItems = workingItems()
                if !canonicalWorkingItems.isEmpty {
                    let nextSequenceIndex = max((canonicalWorkingItems.map(\.sequenceIndex).max() ?? -1) + 1, 0)
                    stored.transcript = AgentTranscriptIO.buildTranscript(
                        from: canonicalWorkingItems,
                        terminalState: lastRunState,
                        nextSequenceIndex: nextSequenceIndex,
                        policy: .canonical
                    )
                }
            }
            if let transcript = stored.transcript {
                stored.transcript = AgentTranscriptIO.persistedTranscript(transcript)
            }
        }
        stored.items = []
        stored.serializationVersion = AgentSession.currentSerializationVersion
        if let fileURL {
            stored.fileURL = fileURL
        }
        if let savedAt {
            stored.savedAt = savedAt
        }
        let metadata = preparedSessionMetadata(
            transcript: stored.transcript,
            workingItems: workingItemsCache ?? [],
            existingItemCount: stored.itemCount,
            existingProjectionCounts: stored.transcriptProjectionCounts,
            existingLastUserMessageAt: stored.lastUserMessageAt,
            trustedCanonicalItemCount: trustedCanonicalItemCount,
            preserveProvidedValues: preparation == .alreadyCanonicalTranscript
        )
        stored.itemCount = metadata.itemCount
        stored.transcriptProjectionCounts = metadata.transcriptProjectionCounts
        stored.lastUserMessageAt = metadata.lastUserMessageAt
        return stored
    }

    private func normalizeLoadedSession(
        _ session: AgentSession,
        fileURL: URL
    ) -> AgentSession {
        let policy = AgentTranscriptImportPolicy.canonical
        let persistedLastRunState = session.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))
        let restoredLastRunStateRaw = AgentSessionRestoreSupport.coldRestoredLastRunStateRaw(session.lastRunState)
        let repairTerminalState = (persistedLastRunState?.isActive == true) ? nil : persistedLastRunState
        let importTerminalState = persistedLastRunState
        let repairContext = AgentTranscriptQualityRepair.Context.coldRestore(agentKindRaw: session.agentKind)
        let storedTranscript = session.transcript
        var workingItems: [AgentChatItem] = {
            if session.items.isEmpty, let storedTranscript {
                return AgentTranscriptIO.workingSourceItems(from: storedTranscript)
            }
            return session.items.map { $0.toItem() }
        }()
        let repairedWorkingCount: Int = if let repairTerminalState {
            AgentTranscriptQualityRepair.finalizePendingTerminalTools(
                in: &workingItems,
                terminalState: repairTerminalState,
                context: repairContext,
                nonToolBoundary: 200
            )
        } else {
            0
        }
        let nextSequenceIndex = max(
            storedTranscript?.nextSequenceIndex ?? 0,
            (workingItems.map(\.sequenceIndex).max() ?? -1) + 1
        )
        let normalizedTranscript: AgentTranscript?
        if let storedTranscript {
            let shouldRebuildFromWorkingItems = repairedWorkingCount > 0
                || AgentTranscriptIO.containsRowsExcludedByPolicy(in: storedTranscript, policy: policy)
                || (repairTerminalState != nil && AgentTranscriptQualityRepair.terminalMetadataRepairNeeded(in: storedTranscript))
            if shouldRebuildFromWorkingItems {
                normalizedTranscript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                    existingTranscript: storedTranscript,
                    workingItems: workingItems,
                    terminalState: importTerminalState,
                    nextSequenceIndex: nextSequenceIndex,
                    policy: policy
                )
            } else {
                normalizedTranscript = AgentTranscriptIO.runtimeNormalizedTranscript(storedTranscript)
            }
        } else if !workingItems.isEmpty {
            normalizedTranscript = AgentTranscriptIO.buildTranscript(
                from: workingItems,
                terminalState: importTerminalState,
                nextSequenceIndex: nextSequenceIndex,
                policy: policy
            )
        } else {
            normalizedTranscript = nil
        }
        let runtimeTranscript = normalizedTranscript.map {
            let runtimeNormalized = AgentTranscriptPolicyPipeline.runtimeTranscript($0).transcript
            return AgentSessionRestoreSupport.sanitizeColdRestoredTranscript(runtimeNormalized)
        }
        let runtimeWorkingItems = runtimeTranscript.map(AgentTranscriptIO.workingSourceItems(from:)) ?? workingItems
        var runtimeSession = session
        runtimeSession.serializationVersion = AgentSession.currentSerializationVersion
        runtimeSession.fileURL = fileURL
        runtimeSession.lastRunState = restoredLastRunStateRaw
        runtimeSession.transcript = runtimeTranscript
        runtimeSession.items = runtimeWorkingItems.map {
            AgentChatItemPersist(from: $0, sanitizeToolResults: false)
        }
        if let runtimeTranscript {
            let projectionCounts = computeProjectionCounts(in: runtimeTranscript)
            runtimeSession.itemCount = projectionCounts.canonicalVisibleRowCount
            runtimeSession.transcriptProjectionCounts = projectionCounts
            runtimeSession.lastUserMessageAt = computeLastUserMessageAt(in: runtimeTranscript)
        } else if !runtimeWorkingItems.isEmpty {
            runtimeSession.itemCount = runtimeWorkingItems.count
            runtimeSession.transcriptProjectionCounts = .init(
                canonicalVisibleRowCount: runtimeWorkingItems.count,
                defaultPresentedRowCount: runtimeWorkingItems.count
            )
            runtimeSession.lastUserMessageAt = computeLastUserMessageAt(in: runtimeSession.items)
        }
        return runtimeSession
    }

    /// Under debug isolation, a session file or index is used only when it resolves inside the
    /// profile's workspace storage, so a link to another profile's file is neither read nor
    /// replaced, and a refused index is rebuilt in memory only.
    private func requireProfileFile(_ fileURL: URL) throws {
        try WorkspaceStoragePaths.requireProfileLocation(fileURL, within: workspaceRootURL())
    }

    // MARK: - Metadata Index Helpers

    private func canonicalMetadataFolderKey(_ folder: URL) -> URL {
        folder.standardizedFileURL
    }

    private func metadataIndexFileURL(forAgentSessionsFolder folder: URL) -> URL {
        folder.appendingPathComponent("AgentSessionIndex.json")
    }

    private func agentSessionFilename(for id: UUID) -> String {
        "AgentSession-\(id.uuidString).json"
    }

    private func agentSessionFileURL(id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(agentSessionFilename(for: id))
    }

    private func agentSessionID(fromFilename filename: String) -> UUID? {
        guard filename.hasPrefix("AgentSession-"), filename.hasSuffix(".json") else { return nil }
        let prefixLength = "AgentSession-".count
        let suffixLength = ".json".count
        guard filename.count > prefixLength + suffixLength else { return nil }
        let start = filename.index(filename.startIndex, offsetBy: prefixLength)
        let end = filename.index(filename.endIndex, offsetBy: -suffixLength)
        return UUID(uuidString: String(filename[start ..< end]))
    }

    private func metadataResourceValues(for fileURL: URL) -> (size: Int64?, modified: Date?) {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize.map(Int64.init)
        return (size, values?.contentModificationDate)
    }

    private func metadataRecord(from session: AgentSession, fileURL: URL) -> AgentSessionMetadataRecord {
        let values = metadataResourceValues(for: fileURL)
        return AgentSessionMetadataRecord.record(
            from: session,
            fileURL: fileURL,
            observedFileSize: values.size,
            observedFileModificationDate: values.modified
        )
    }

    private func readMetadataIndexIfAvailable(folder: URL, preferCache: Bool = true) async -> AgentSessionMetadataIndex? {
        #if DEBUG
            let readStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        let key = canonicalMetadataFolderKey(folder)
        if preferCache, let cached = metadataIndexCacheByFolder[key] {
            guard cached.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                metadataIndexCacheByFolder.removeValue(forKey: key)
                return nil
            }
            #if DEBUG
                if let readStartMS {
                    WorkspaceRestorePerfLog.log(
                        "agentSessionIndex.memoryRead status=hit entries=\(cached.entries.count) quarantined=\(cached.quarantinedFiles.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return cached
        }
        let fileURL = metadataIndexFileURL(forAgentSessionsFolder: folder)
        guard WorkspaceStoragePaths.admitsProfileLocation(fileURL, within: workspaceRootURL()),
              FileManager.default.fileExists(atPath: fileURL.path)
        else {
            metadataIndexCacheByFolder.removeValue(forKey: key)
            #if DEBUG
                if let readStartMS {
                    WorkspaceRestorePerfLog.log(
                        "agentSessionIndex.diskRead status=missing duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            let index = try decoder.decode(AgentSessionMetadataIndex.self, from: data)
            guard index.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                metadataIndexCacheByFolder.removeValue(forKey: key)
                #if DEBUG
                    if let readStartMS {
                        WorkspaceRestorePerfLog.log(
                            "agentSessionIndex.diskRead status=schemaMismatch entries=\(index.entries.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: readStartMS))"
                        )
                    }
                #endif
                return nil
            }
            metadataIndexCacheByFolder[key] = index
            #if DEBUG
                if let readStartMS {
                    WorkspaceRestorePerfLog.log(
                        "agentSessionIndex.diskRead status=hit entries=\(index.entries.count) quarantined=\(index.quarantinedFiles.count) bytes=\(data.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return index
        } catch {
            metadataIndexCacheByFolder.removeValue(forKey: key)
            #if DEBUG
                if let readStartMS {
                    WorkspaceRestorePerfLog.log(
                        "agentSessionIndex.diskRead status=error duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: readStartMS)) error=\(String(describing: error))"
                    )
                }
            #endif
            return nil
        }
    }

    private func writeMetadataIndex(_ index: AgentSessionMetadataIndex, folder: URL) async throws {
        #if DEBUG
            let writeStartMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        let key = canonicalMetadataFolderKey(folder)
        let indexURL = metadataIndexFileURL(forAgentSessionsFolder: folder)
        try requireProfileFile(indexURL)
        var normalized = index
        normalized.schemaVersion = AgentSessionMetadataIndex.currentSchemaVersion
        normalized.entries = normalized.entries.sortedForAgentSessionMetadataIndex()
        let data = try encoder.encode(normalized)
        metadataIndexCacheByFolder[key] = normalized
        try data.write(to: indexURL, options: .atomic)
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent(
                "cleanup.metadata.writeIndex",
                startMS: writeStartMS,
                fields: [
                    "entries": String(normalized.entries.count),
                    "quarantined": String(normalized.quarantinedFiles.count)
                ]
            )
        #endif
    }

    private func upsertMetadataRecord(_ record: AgentSessionMetadataRecord, folder: URL) async {
        do {
            let key = canonicalMetadataFolderKey(folder)
            var index: AgentSessionMetadataIndex = if let cached = metadataIndexCacheByFolder[key] {
                cached
            } else if let existing = await readMetadataIndexIfAvailable(folder: folder) {
                existing
            } else {
                AgentSessionMetadataIndex()
            }
            index.entries.removeAll { existing in
                existing.id == record.id || existing.filename == record.filename
            }
            index.entries.append(record)
            index.generatedAt = Date()
            metadataIndexCacheByFolder[key] = index
            try await writeMetadataIndex(index, folder: folder)
        } catch {
            // Session files remain authoritative; a later backfill/reconcile can repair the index.
        }
    }

    private func upsertMetadataRecordIfIndexPresent(_ session: AgentSession, fileURL: URL) async {
        let folder = fileURL.deletingLastPathComponent()
        guard var index = await readMetadataIndexIfAvailable(folder: folder) else { return }
        let record = metadataRecord(from: session, fileURL: fileURL)
        if let existing = index.entries.first(where: { $0.id == record.id }),
           existing.matchesIndexedSessionMetadata(record)
        {
            return
        }
        index.entries.removeAll { existing in
            existing.id == record.id || existing.filename == record.filename
        }
        index.entries.append(record)
        index.generatedAt = Date()
        try? await writeMetadataIndex(index, folder: folder)
    }

    private func removeMetadataRecords(
        matching shouldRemove: (AgentSessionMetadataRecord) -> Bool,
        folder: URL
    ) async {
        #if DEBUG
            let removeStartMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
            var debugEntriesBefore = 0
            var debugEntriesAfter = 0
            var debugChanged = false
            defer {
                AgentModePerfDiagnostics.durationEvent(
                    "cleanup.metadata.removeRecords",
                    startMS: removeStartMS,
                    fields: [
                        "entriesBefore": String(debugEntriesBefore),
                        "entriesAfter": String(debugEntriesAfter),
                        "changed": String(debugChanged)
                    ]
                )
            }
        #endif
        guard var index = await readMetadataIndexIfAvailable(folder: folder) else { return }
        let originalCount = index.entries.count
        #if DEBUG
            debugEntriesBefore = originalCount
            debugEntriesAfter = originalCount
        #endif
        index.entries.removeAll(where: shouldRemove)
        #if DEBUG
            debugEntriesAfter = index.entries.count
            debugChanged = index.entries.count != originalCount
        #endif
        guard index.entries.count != originalCount else { return }
        index.generatedAt = Date()
        try? await writeMetadataIndex(index, folder: folder)
    }

    private func agentSessionFiles(in folder: URL) throws -> [URL] {
        #if DEBUG
            let scanStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        let contents = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )
        let jsonFiles = contents.filter {
            $0.pathExtension.lowercased() == "json"
                && $0.lastPathComponent.hasPrefix("AgentSession-")
        }
        let sorted = jsonFiles.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return lhsDate > rhsDate
        }
        #if DEBUG
            if let scanStartMS {
                WorkspaceRestorePerfLog.log(
                    "agentSessionIndex.fileScan scannedSessionFiles=\(sorted.count) directoryEntries=\(contents.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: scanStartMS))"
                )
            }
        #endif
        return sorted
    }

    private func metadataIndexNeedsFilenameReconciliation(_ index: AgentSessionMetadataIndex, folder: URL) throws -> Bool {
        #if DEBUG
            let reconcileCheckStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        let fileNames = try Set(agentSessionFiles(in: folder).map(\.lastPathComponent))
        let indexedNames = Set(index.entries.map(\.filename))
        let needsReconciliation = fileNames != indexedNames
        #if DEBUG
            if let reconcileCheckStartMS {
                WorkspaceRestorePerfLog.log(
                    "agentSessionIndex.reconcileCheck needsRebuild=\(needsReconciliation) scannedSessionFiles=\(fileNames.count) indexedEntries=\(indexedNames.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: reconcileCheckStartMS))"
                )
            }
        #endif
        return needsReconciliation
    }

    private func rebuildMetadataIndex(folder: URL) async throws -> AgentSessionMetadataIndex {
        let key = canonicalMetadataFolderKey(folder)
        #if DEBUG
            let rebuildStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        let now = Date()
        let files = try agentSessionFiles(in: folder)
        var records: [AgentSessionMetadataRecord] = []
        var quarantinedFiles: [AgentSessionMetadataQuarantineRecord] = []
        records.reserveCapacity(files.count)

        for fileURL in files {
            let values = metadataResourceValues(for: fileURL)
            do {
                // Load a lightweight stub (transcript=nil). Transcript-derived v5 fields
                // (duration primitives, keyPaths, toolCount, activity bounds) are left empty
                // here and computed on demand by the `history` tool — see
                // `AgentSessionMetadataRecord.enrichingTranscriptDerivedFields(from:)`. This
                // keeps the shared index rebuild — which feeds the agent-mode sidebar and
                // workspace restore — from decoding every full session transcript just to
                // precompute fields only history consumes. The save/load path still populates
                // these fields for free for sessions touched through normal app use.
                let stub = try await loadAgentSessionStub(
                    from: fileURL,
                    recoverMissingMetadata: false
                )
                records.append(
                    AgentSessionMetadataRecord.record(
                        from: stub,
                        fileURL: fileURL,
                        observedFileSize: values.size,
                        observedFileModificationDate: values.modified,
                        lastIndexedAt: now
                    )
                )
            } catch {
                quarantinedFiles.append(
                    AgentSessionMetadataQuarantineRecord(
                        filename: fileURL.lastPathComponent,
                        observedFileSize: values.size,
                        observedFileModificationDate: values.modified,
                        errorDescription: String(describing: error),
                        lastAttemptedAt: now
                    )
                )
            }
        }

        let index = AgentSessionMetadataIndex(
            generatedAt: now,
            lastReconciledAt: now,
            entries: records.sortedForAgentSessionMetadataIndex(),
            quarantinedFiles: quarantinedFiles
        )
        try? await writeMetadataIndex(index, folder: folder)
        metadataIndexReconciledThisProcess.insert(key)
        #if DEBUG
            if let rebuildStartMS {
                WorkspaceRestorePerfLog.log(
                    "agentSessionIndex.rebuild scannedSessionFiles=\(files.count) records=\(records.count) quarantined=\(quarantinedFiles.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: rebuildStartMS))"
                )
            }
        #endif
        return index
    }

    private func reconcileMetadataIndex(folder: URL) async throws -> AgentSessionMetadataIndex {
        try await rebuildMetadataIndex(folder: folder)
    }

    private func scheduleMetadataIndexReconciliationIfNeeded(
        folder: URL,
        delaySeconds: TimeInterval = 0,
        reason: String = "metadataIndexBackfill",
        workspaceID: UUID? = nil
    ) {
        let key = canonicalMetadataFolderKey(folder)
        let alreadyReconciled = metadataIndexReconciledThisProcess.contains(key)
        let existingTaskState = metadataIndexReconciliationTasksByFolder[key]
        let alreadyScheduled = existingTaskState != nil
        let effectiveDelaySeconds = max(delaySeconds, 0)
        let promotesDelayedReconciliation = existingTaskState.map {
            $0.delaySeconds > 0 && effectiveDelaySeconds == 0
        } ?? false
        let willSchedule = !alreadyReconciled && (!alreadyScheduled || promotesDelayedReconciliation)
        #if DEBUG
            WorkspaceRestorePerfLog.event(
                "agentSessionIndex.reconcileScheduled",
                fields: [
                    "workspaceID": WorkspaceRestorePerfLog.shortID(workspaceID),
                    "delayMS": "\(Int((effectiveDelaySeconds * 1000).rounded()))",
                    "reason": reason,
                    "alreadyScheduled": "\(alreadyScheduled)",
                    "alreadyReconciled": "\(alreadyReconciled)",
                    "scheduled": "\(willSchedule)"
                ]
            )
        #endif
        guard willSchedule else { return }
        if promotesDelayedReconciliation {
            existingTaskState?.task.cancel()
        }
        let taskID = UUID()
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await reconcileMetadataIndexInBackground(
                folder: folder,
                delaySeconds: effectiveDelaySeconds,
                taskID: taskID
            )
        }
        metadataIndexReconciliationTasksByFolder[key] = MetadataIndexReconciliationTaskState(
            id: taskID,
            task: task,
            delaySeconds: effectiveDelaySeconds
        )
    }

    private func reconcileMetadataIndexInBackground(
        folder: URL,
        delaySeconds: TimeInterval = 0,
        taskID: UUID
    ) async {
        let key = canonicalMetadataFolderKey(folder)
        defer {
            if metadataIndexReconciliationTasksByFolder[key]?.id == taskID {
                metadataIndexReconciliationTasksByFolder.removeValue(forKey: key)
            }
        }
        if delaySeconds > 0 {
            let nanoseconds = UInt64(min(delaySeconds, Double(UInt64.max) / 1_000_000_000) * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
                try Task.checkCancellation()
            } catch {
                return
            }
        }
        do {
            _ = try await reconcileMetadataIndex(folder: folder)
        } catch {
            // Best-effort: session files remain authoritative, and explicit force-reconcile can repair later.
        }
    }

    func fastMetadataRecordsIfAvailable(for workspace: WorkspaceModel) async throws -> FastMetadataRecordsResult? {
        let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        guard location.folders.count == 1, let folder = location.folders.first, location.lookupError == nil else { return nil }
        let cached = metadataIndexCacheByFolder[canonicalMetadataFolderKey(folder)] != nil
        guard let index = await readMetadataIndexIfAvailable(folder: folder) else { return nil }
        return FastMetadataRecordsResult(
            records: records(in: index, for: workspace.id).sortedForAgentSessionMetadataIndex(),
            source: cached ? .memoryIndex : .diskIndex
        )
    }

    private func records(in index: AgentSessionMetadataIndex, for workspaceID: UUID) -> [AgentSessionMetadataRecord] {
        var seen = Set<UUID>()
        return index.entries.filter { record in
            (record.workspaceID == nil || record.workspaceID == workspaceID)
                && agentSessionID(fromFilename: record.filename) == record.id
                && seen.insert(record.id).inserted
        }
    }

    func metadataRecordForSessionID(_ id: UUID, for workspace: WorkspaceModel) async throws -> AgentSessionMetadataRecord? {
        try await metadataWithSource(id, for: workspace)?.record
    }

    func metadataWithSource(_ id: UUID, for workspace: WorkspaceModel) async throws -> (record: AgentSessionMetadataRecord, source: URL)? {
        let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        guard let fileURL = try location.selectedFiles(id: id)[id] else { return nil }
        let stub = try await loadAgentSessionStub(from: fileURL)
        guard stub.workspaceID == nil || stub.workspaceID == workspace.id else { throw CocoaError(.fileReadCorruptFile) }
        return (metadataRecord(from: stub, fileURL: fileURL), fileURL)
    }

    private func metadataRecords(
        for workspace: WorkspaceModel,
        limit: Int? = nil,
        streaming: Bool = false
    ) async throws -> [AgentSessionMetadataRecord] {
        let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        let needsSelection = location.folders.count > 1 || location.lookupError != nil
        let selected = try needsSelection ? location.selectedFiles(report: reportListingIssue) : nil
        let contributingFolders = selected.map { Set($0.values.map { $0.deletingLastPathComponent() }) }
        var records: [AgentSessionMetadataRecord] = []
        for folder in location.folders {
            if contributingFolders?.contains(folder) == false {
                continue
            }
            let index: AgentSessionMetadataIndex
            do {
                if let cached = await readMetadataIndexIfAvailable(folder: folder),
                   try selected == nil || !metadataIndexNeedsFilenameReconciliation(cached, folder: folder)
                {
                    scheduleMetadataIndexReconciliationIfNeeded(
                        folder: folder,
                        delaySeconds: streaming ? Self.sidebarStreamMetadataIndexReconciliationDelaySeconds : 0,
                        reason: streaming ? "sidebarStreamHotIndex" : "metadataIndexBackfill",
                        workspaceID: workspace.id
                    )
                    index = cached
                } else {
                    index = try await rebuildMetadataIndex(folder: folder)
                }
            } catch {
                // A second directory scan can fail while the chosen files are still readable by name.
                let files = try selected ?? location.selectedFiles(report: reportListingIssue)
                for file in files.values where file.deletingLastPathComponent() == folder {
                    guard let stub = try? await loadAgentSessionStub(from: file),
                          stub.workspaceID == nil || stub.workspaceID == workspace.id else { continue }
                    records.append(metadataRecord(from: stub, fileURL: file))
                }
                continue
            }
            let entries = self.records(in: index, for: workspace.id)
            if let selected {
                records += entries.filter { selected[$0.id] == folder.appendingPathComponent($0.filename) }
            } else {
                records += entries
            }
        }
        let sorted = records.sortedForAgentSessionMetadataIndex()
        guard let limit else { return sorted }
        return Array(sorted.prefix(max(limit, 0)))
    }

    func indexedAgentSessionMetadataRecords(for workspace: WorkspaceModel) async throws -> [AgentSessionMetadataRecord] {
        try await metadataRecords(for: workspace)
    }

    func sidebarStreamMetadataRecords(for workspace: WorkspaceModel) async throws -> [AgentSessionMetadataRecord] {
        try await metadataRecords(for: workspace, streaming: true)
    }

    /// The chats whose files the last index rebuild couldn't read, even if one was read or saved since.
    func unreadableSessionIDs(for workspace: WorkspaceModel) async -> Set<UUID> {
        guard let location = try? WorkspaceSessionLocation(workspace, root: workspaceRootURL()) else { return [] }
        var ids: Set<UUID> = []
        for folder in location.folders {
            let files = await readMetadataIndexIfAvailable(folder: folder)?.quarantinedFiles ?? []
            ids.formUnion(files.compactMap { agentSessionID(fromFilename: $0.filename) })
        }
        return ids
    }

    /// Prepares a retired workspace's session copies without changing either storage tree.
    /// The coordinator prepares Chat sidecars too before allowing either family to write.
    func prepareWorkspaceSessionRehome(
        from sourceWorkspace: WorkspaceModel,
        to destinationWorkspace: WorkspaceModel
    ) async throws -> WorkspaceSessionSidecarPreparedBatch? {
        let sourceFolder = try WorkspaceSessionLocation(sourceWorkspace, root: workspaceRootURL()).consolidationFolder()
        let destinationFolder = try WorkspaceSessionLocation(destinationWorkspace, root: workspaceRootURL()).consolidationFolder()
        try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
            source: sourceFolder,
            destination: destinationFolder
        )
        let sourceFiles = try WorkspaceSessionSidecarMigration.sessionFileURLs(
            in: sourceFolder,
            prefix: "AgentSession-"
        )

        for sourceURL in sourceFiles {
            await diskWriter.waitUntilIdle(for: sourceURL.standardizedFileURL)
            let destinationURL = destinationFolder
                .appendingPathComponent(sourceURL.lastPathComponent)
                .standardizedFileURL
            await diskWriter.waitUntilIdle(for: destinationURL)
        }
        try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
            source: sourceFolder,
            destination: destinationFolder
        )
        let prepared = try WorkspaceSessionSidecarMigration.prepareCopies(
            from: sourceFolder,
            to: destinationFolder,
            filenamePrefix: "AgentSession-",
            canonicalWorkspaceID: destinationWorkspace.id
        )

        return WorkspaceSessionSidecarPreparedBatch(
            sourceFolder: sourceFolder,
            destinationFolder: destinationFolder,
            filenamePrefix: "AgentSession-",
            copies: prepared
        )
    }

    /// Commits one already-preflighted Agent batch. Source files remain untouched, and the metadata
    /// index is rebuilt only after every prepared destination write succeeds.
    func commitWorkspaceSessionRehome(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) async throws {
        for copy in batch.copies {
            let destinationURL = copy.destinationURL.standardizedFileURL
            guard !deletedSessionFileURLs.contains(destinationURL) else {
                let rawID = destinationURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "AgentSession-", with: "")
                guard let sessionID = UUID(uuidString: rawID) else {
                    throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(destinationURL)
                }
                throw AgentSessionDataError.sessionDeleted(sessionID)
            }
        }
        try await diskWriter.commitPreparedWorkspaceSessionSidecarBatch(batch)
        guard !batch.copies.isEmpty else { return }
        do {
            for copy in batch.copies {
                let destinationURL = copy.destinationURL.standardizedFileURL
                let rawID = destinationURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "AgentSession-", with: "")
                guard let sessionID = UUID(uuidString: rawID) else {
                    throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(destinationURL)
                }
                try requireSessionNotDeleted(
                    sessionID,
                    fileURL: destinationURL
                )
            }
            _ = try await reconcileMetadataIndex(folder: batch.destinationFolder)
        } catch {
            // The files are already published here, so failing without withdrawing them would leave
            // exactly the half-merged canonical workspace that a later family's rejection would.
            await rollbackWorkspaceSessionRehome(batch)
            throw error
        }
    }

    /// Withdraws an Agent batch this service already committed, after a later step of the same
    /// consolidation failed.
    ///
    /// Returns the destinations that could not be returned to their pre-commit state, so the
    /// coordinator can disclose the residue instead of reporting a clean skip.
    @discardableResult
    func rollbackWorkspaceSessionRehome(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) async -> [URL] {
        let unresolved = await diskWriter.rollbackPreparedWorkspaceSessionSidecarBatch(batch)
        guard batch.copies.contains(where: \.destinationState.requiresWrite) else {
            return unresolved
        }
        // The metadata index is derived from the destination folder, so it keeps advertising the
        // withdrawn sessions until it is rebuilt.
        _ = try? await reconcileMetadataIndex(folder: batch.destinationFolder)
        return unresolved
    }

    // MARK: - Public API

    /// Recheck after the writer drains. A replacement file can belong to a different chat.
    private static func checkedDestination(_ file: URL, id: UUID, workspace: WorkspaceModel, root: URL) throws -> AgentSessionHeader? {
        let location = try WorkspaceSessionLocation(workspace, root: root)
        if let error = location.lookupError {
            throw error
        }
        let folder = file.deletingLastPathComponent()
        guard folder == location.primary || location.folders.contains(folder),
              file.lastPathComponent == "AgentSession-\(id).json" else { throw CocoaError(.fileReadInvalidFileName) }
        try WorkspaceStoragePaths.requireProfileLocation(file, within: root)
        guard try WorkspaceSessionLocation.entry(file, mode_t(S_IFREG)) != nil else { return nil }
        let header = try JSONDecoder().decode(AgentSessionHeader.self, from: Data(contentsOf: file, options: .mappedIfSafe))
        guard header.id == id, header.workspaceID == nil || header.workspaceID == workspace.id else { throw CocoaError(.fileReadCorruptFile) }
        return header
    }

    /// Save an AgentSession for a given workspace, returning the file URL on success.
    func saveAgentSession(
        _ session: AgentSession,
        for workspace: WorkspaceModel,
        preparation: SavePreparation = .canonicalize,
        trustedCanonicalItemCount: Int? = nil
    ) async throws -> URL {
        let root = workspaceRootURL()
        let id = session.id
        guard session.workspaceID == nil || session.workspaceID == workspace.id else { throw CocoaError(.fileWriteUnknown) }
        let fileURL: URL
        if let source = session.fileURL {
            fileURL = source.standardizedFileURL
        } else {
            let location = try WorkspaceSessionLocation(workspace, root: root)
            fileURL = try location.selectedFiles(id: id)[id] ?? agentSessionFileURL(id: id, in: location.primary)
        }
        let agentSessionsFolder = fileURL.deletingLastPathComponent()
        try requireSessionNotDeleted(id, fileURL: fileURL)
        try requireProfileFile(fileURL)

        let sessionToSave = sessionPreparedForStorage(
            session,
            fileURL: fileURL,
            savedAt: Date(),
            preparation: preparation,
            trustedCanonicalItemCount: trustedCanonicalItemCount
        )
        let freshEncoder = JSONEncoder()
        let data = try freshEncoder.encode(sessionToSave)
        try await diskWriter.enqueueAndWait(data: data, url: fileURL) {
            _ = try Self.checkedDestination(fileURL, id: id, workspace: workspace, root: root)
            try FileManager.default.createDirectory(at: agentSessionsFolder, withIntermediateDirectories: true)
        }
        try requireSessionNotDeleted(session.id, fileURL: fileURL)
        await upsertMetadataRecord(metadataRecord(from: sessionToSave, fileURL: fileURL), folder: agentSessionsFolder)
        try requireSessionNotDeleted(session.id, fileURL: fileURL)
        return fileURL
    }

    func renameAgentSession(
        id: UUID,
        to newName: String,
        for workspace: WorkspaceModel
    ) async throws {
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, var session = try await loadAgentSession(id: id, for: workspace), session.name != validatedName else { return }
        session.name = validatedName
        _ = try await saveAgentSession(session, for: workspace)
    }

    /// Load an AgentSession from disk.
    func loadAgentSession(from fileURL: URL, workspaceID: UUID? = nil) async throws -> AgentSession {
        let filename = fileURL.lastPathComponent
        guard filename.starts(with: "AgentSession-"), filename.hasSuffix(".json") else {
            throw AgentSessionDataError.invalidFilename(filename)
        }
        try requireProfileFile(fileURL)
        try WorkspaceSessionLocation.entry(fileURL, mode_t(S_IFREG))

        do {
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            let session = try decoder.decode(AgentSession.self, from: data)
            guard session.id == agentSessionID(fromFilename: filename),
                  workspaceID == nil || session.workspaceID == nil || session.workspaceID == workspaceID
            else { throw CocoaError(.fileReadCorruptFile) }
            var runtimeSession = normalizeLoadedSession(session, fileURL: fileURL)
            runtimeSession.worktreeMergeOperations = await AgentSessionWorktreeMergeReconciler.reconcile(runtimeSession.worktreeMergeOperations)
            await upsertMetadataRecordIfIndexPresent(runtimeSession, fileURL: fileURL)
            return runtimeSession
        } catch {
            throw AgentSessionDataError.loadFailed(error)
        }
    }

    /// Load a lightweight AgentSession suitable for session lists without decoding full items.
    func loadAgentSessionStub(
        from fileURL: URL,
        recoverMissingMetadata: Bool = false
    ) async throws -> AgentSession {
        let filename = fileURL.lastPathComponent
        guard filename.starts(with: "AgentSession-"), filename.hasSuffix(".json") else {
            throw AgentSessionDataError.invalidFilename(filename)
        }
        try requireProfileFile(fileURL)
        try WorkspaceSessionLocation.entry(fileURL, mode_t(S_IFREG))

        do {
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            let header = try decoder.decode(AgentSessionHeader.self, from: data)
            guard header.id == agentSessionID(fromFilename: filename) else { throw CocoaError(.fileReadCorruptFile) }
            var recoveredLastUserMessageAt = header.lastUserMessageAt
            var recoveredProjectionCounts = header.transcriptProjectionCounts
            var count = recoveredProjectionCounts?.canonicalVisibleRowCount ?? header.itemCount ?? 0

            if recoverMissingMetadata,
               header.lastUserMessageAt == nil || header.itemCount == nil || header.transcriptProjectionCounts == nil,
               let fullSession = try? decoder.decode(AgentSession.self, from: data)
            {
                let normalized = normalizeLoadedSession(fullSession, fileURL: fileURL)
                if let transcript = normalized.transcript {
                    recoveredLastUserMessageAt = recoveredLastUserMessageAt ?? computeLastUserMessageAt(in: transcript)
                    let projectionCounts = computeProjectionCounts(in: transcript)
                    recoveredProjectionCounts = recoveredProjectionCounts ?? projectionCounts
                    if header.itemCount == nil {
                        count = projectionCounts.canonicalVisibleRowCount
                    }
                } else {
                    recoveredLastUserMessageAt = recoveredLastUserMessageAt ?? computeLastUserMessageAt(in: normalized.items)
                    recoveredProjectionCounts = recoveredProjectionCounts ?? .init(
                        canonicalVisibleRowCount: normalized.items.count,
                        defaultPresentedRowCount: normalized.items.count
                    )
                    if header.itemCount == nil {
                        count = normalized.items.count
                    }
                }
                count = recoveredProjectionCounts?.canonicalVisibleRowCount ?? count
            }
            var stub = AgentSession(
                id: header.id,
                serializationVersion: header.serializationVersion ?? AgentSession.legacyUnversionedSerializationVersion,
                workspaceID: header.workspaceID,
                composeTabID: header.composeTabID,
                name: header.name,
                savedAt: header.savedAt,
                fileURL: fileURL,
                items: [],
                transcript: nil,
                itemCount: count,
                transcriptProjectionCounts: recoveredProjectionCounts,
                lastUserMessageAt: recoveredLastUserMessageAt,
                agentKind: header.agentKind,
                agentModel: header.agentModel,
                agentReasoningEffort: header.agentReasoningEffort,
                acpModelParameterSelections: header.acpModelParameterSelections ?? [],
                lastRunState: AgentSessionRestoreSupport.coldRestoredLastRunStateRaw(header.lastRunState),
                providerSessionID: header.providerSessionID,
                providerCleanupHandle: header.providerCleanupHandle,
                autoEditEnabled: header.autoEditEnabled,
                codexConversationID: header.codexConversationID,
                codexRolloutPath: header.codexRolloutPath,
                codexModel: header.codexModel,
                codexReasoningEffort: header.codexReasoningEffort,
                codexContextWindow: header.codexContextWindow,
                codexLastTotalTokens: header.codexLastTotalTokens,
                codexTotalTotalTokens: header.codexTotalTotalTokens,
                codexMcpSessionKey: header.codexMcpSessionKey,
                contextWindowCapacity: header.contextWindowCapacity?.value,
                parentSessionID: header.parentSessionID,
                pendingHandoffPayload: header.pendingHandoffPayload,
                pendingHandoffCreatedAt: header.pendingHandoffCreatedAt,
                pendingHandoffSourceItemID: header.pendingHandoffSourceItemID,
                pendingHandoffDefersProviderLockUntilSend: header.pendingHandoffDefersProviderLockUntilSend ?? false,
                isMCPOriginated: header.isMCPOriginated ?? false,
                worktreeBindings: header.worktreeBindings ?? [],
                worktreeMergeOperations: header.worktreeMergeOperations ?? []
            )
            stub.unsentMessage = header.unsentMessage?.value
            return stub
        } catch {
            throw AgentSessionDataError.loadFailed(error)
        }
    }

    /// Select one file per chat before sorting by modification date.
    func listAgentSessions(for workspace: WorkspaceModel, requireComplete: Bool = false) async throws -> [URL] {
        let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        let jsonFiles = try location.selectedFiles(requireComplete: requireComplete, report: reportListingIssue).values
        let datedFiles = jsonFiles.map { url in
            let modificationDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return (url: url, modificationDate: modificationDate)
        }
        return datedFiles.sorted { lhs, rhs in
            lhs.modificationDate > rhs.modificationDate
        }.map(\.url)
    }

    func recentSessions(for workspace: WorkspaceModel, limit: Int = 10) async throws -> [AgentSessionMeta] {
        try await listAgentSessionsMeta(for: workspace, limit: limit)
    }

    func listAgentSessionsMeta(for workspace: WorkspaceModel, limit: Int? = nil) async throws -> [AgentSessionMeta] {
        try await metadataRecords(for: workspace, limit: limit).map { $0.agentSessionMeta() }
    }

    /// Resolves a session reference (UUID string only) to a session ID.
    func resolveAgentSessionID(
        reference: String,
        for workspace: WorkspaceModel
    ) async throws -> UUID? {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let uuid = UUID(uuidString: trimmed) else { return nil }
        return try await loadAgentSession(id: uuid, for: workspace) != nil ? uuid : nil
    }

    func loadAgentSession(
        reference: String,
        for workspace: WorkspaceModel
    ) async throws -> AgentSession? {
        guard let sessionID = try await resolveAgentSessionID(reference: reference, for: workspace) else {
            return nil
        }
        return try await loadAgentSession(id: sessionID, for: workspace)
    }

    func findAgentSession(id: UUID, for workspace: WorkspaceModel) async throws -> AgentSession? {
        try await loadAgentSession(id: id, for: workspace)
    }

    func loadAgentSession(id: UUID, for workspace: WorkspaceModel) async throws -> AgentSession? {
        let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        guard let fileURL = try location.selectedFiles(id: id)[id] else { return nil }
        return try await loadAgentSession(from: fileURL, workspaceID: workspace.id)
    }

    /// Find an agent session by compose tab ID.
    func findAgentSessionForTab(_ tabID: UUID, for workspace: WorkspaceModel) async throws -> AgentSession? {
        let records = try await metadataRecords(for: workspace)
        if let best = records
            .filter({ $0.composeTabID == tabID })
            .sortedForAgentSessionMetadataIndex()
            .first,
           let session = try await loadAgentSession(id: best.id, for: workspace)
        {
            return session
        }

        let files = try await listAgentSessions(for: workspace, requireComplete: true)

        for fileURL in files {
            do {
                let stub = try await loadAgentSessionStub(from: fileURL, recoverMissingMetadata: false)
                if stub.composeTabID == tabID, stub.workspaceID == nil || stub.workspaceID == workspace.id {
                    return try await loadAgentSession(from: fileURL, workspaceID: workspace.id)
                }
            } catch {
                continue
            }
        }

        return nil
    }

    func deletionSources(for ids: Set<UUID>, in workspace: WorkspaceModel) throws -> [UUID: URL] {
        let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        var files: [UUID: URL] = [:]
        for id in ids {
            files[id] = try location.selectedFiles(id: id)[id] ?? agentSessionFileURL(id: id, in: location.primary)
        }
        return files
    }

    func deleteAgentSession(id: UUID, for workspace: WorkspaceModel, source: URL? = nil) async throws {
        let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        let file = try location.selectedFiles(id: id)[id] ?? agentSessionFileURL(id: id, in: location.primary)
        guard source == nil || source == file else { throw AgentSessionDataError.sessionDeleted(id) }
        try await deleteSessionFileDurably(file, id: id, workspace: workspace)
    }

    func deleteAgentSessions(forComposeTabID tabID: UUID, for workspace: WorkspaceModel) async throws {
        let failures = await deleteAgentSessions(forComposeTabIDs: [tabID], for: workspace)
        if let failure = failures[tabID] {
            throw failure
        }
    }

    func deleteAgentSessions(
        forComposeTabIDs tabIDs: Set<UUID>,
        for workspace: WorkspaceModel
    ) async -> [UUID: Error] {
        guard !tabIDs.isEmpty else { return [:] }
        let files: [UUID: URL]
        do {
            let location = try WorkspaceSessionLocation(workspace, root: workspaceRootURL())
            files = try location.selectedFiles(requireComplete: true)
        } catch {
            return Dictionary(uniqueKeysWithValues: tabIDs.map { ($0, error) })
        }
        var failures: [UUID: Error] = [:]
        for (id, file) in files {
            let stub: AgentSession
            do {
                stub = try await loadAgentSessionStub(from: file)
            } catch {
                // An index can identify who needs the error, never authorize removal.
                let index = await readMetadataIndexIfAvailable(folder: file.deletingLastPathComponent())
                let tab = index?.entries.first { $0.id == id && $0.filename == file.lastPathComponent }?.composeTabID
                for requested in tabIDs where tab == nil || tab == requested {
                    failures[requested] = error
                }
                continue
            }
            guard let tabID = stub.composeTabID, tabIDs.contains(tabID) else { continue }
            do {
                try await deleteSessionFileDurably(file, id: id, workspace: workspace, tabID: tabID)
            } catch {
                failures[tabID] = error
            }
        }
        return failures
    }

    private func deleteSessionFileDurably(_ fileURL: URL, id: UUID, workspace: WorkspaceModel, tabID: UUID? = nil) async throws {
        try requireProfileFile(fileURL)
        deletedSessionFileURLs.insert(fileURL)
        #if DEBUG
            let tombstoneWaiters = deletionTombstoneWaitersByURL.removeValue(forKey: fileURL) ?? []
            for waiter in tombstoneWaiters {
                waiter.resume()
            }
        #endif
        await diskWriter.waitUntilIdle(for: fileURL)
        do {
            if let header = try Self.checkedDestination(fileURL, id: id, workspace: workspace, root: workspaceRootURL()) {
                guard tabID == nil || header.composeTabID == tabID else { throw CocoaError(.fileReadCorruptFile) }
                try FileManager.default.removeItem(at: fileURL)
            }
            await removeMetadataRecords(matching: { $0.filename == fileURL.lastPathComponent }, folder: fileURL.deletingLastPathComponent())
        } catch {
            deletedSessionFileURLs.remove(fileURL)
            throw error
        }
    }

    /// Only the deleting task removes a file, after draining the writer and rechecking ownership.
    private func requireSessionNotDeleted(_ sessionID: UUID, fileURL: URL) throws {
        if deletedSessionFileURLs.contains(fileURL) {
            throw AgentSessionDataError.sessionDeleted(sessionID)
        }
    }

    #if DEBUG
        func test_setWorkspaceRootOverride(_ root: URL?) {
            workspaceRootOverrideForTesting = root?.standardizedFileURL
        }

        func test_workspaceRootURL() -> URL {
            workspaceRootURL()
        }

        /// A suite that redirects this process-global root has to put back whatever it displaced,
        /// because restoring `nil` points every later reader at the real user profile.
        func test_workspaceRootOverride() -> URL? {
            workspaceRootOverrideForTesting
        }

        func test_setBeforeSessionWriteHook(_ hook: (@Sendable (URL) async -> Void)?) async {
            await diskWriter.test_setBeforeWriteHook(hook)
        }

        func test_waitUntilDeletionTombstone(for fileURL: URL) async {
            let fileURL = fileURL.standardizedFileURL
            guard !deletedSessionFileURLs.contains(fileURL) else { return }
            await withCheckedContinuation { continuation in
                deletionTombstoneWaitersByURL[fileURL, default: []].append(continuation)
            }
        }

        /// Ends the jobs that listing chats starts to rebuild an index. A job still in its delay never writes,
        /// and a due one finishes its write. Call it before deleting a folder that the jobs write into.
        func test_finishMetadataIndexJobs() async {
            let jobs = metadataIndexReconciliationTasksByFolder.values.map(\.task)
            jobs.forEach { $0.cancel() }
            for job in jobs {
                await job.value
            }
        }

        func test_clearMetadataIndexCache(forAgentSessionsFolder folder: URL) async {
            await test_finishMetadataIndexJobs()
            let key = canonicalMetadataFolderKey(folder)
            metadataIndexCacheByFolder.removeValue(forKey: key)
            metadataIndexReconciledThisProcess.remove(key)
        }

        func test_markMetadataIndexReconciledThisProcess(forAgentSessionsFolder folder: URL) {
            metadataIndexReconciledThisProcess.insert(canonicalMetadataFolderKey(folder))
        }

        func test_cachedMetadataIndexEntryCount(forAgentSessionsFolder folder: URL) -> Int? {
            metadataIndexCacheByFolder[canonicalMetadataFolderKey(folder)]?.entries.count
        }
    #endif

    // MARK: - Folder Helpers

    private func workspaceRootURL() -> URL {
        #if DEBUG
            if let workspaceRootOverrideForTesting {
                return workspaceRootOverrideForTesting
            }
        #endif
        return Self.defaultWorkspaceRootURL()
    }
}
