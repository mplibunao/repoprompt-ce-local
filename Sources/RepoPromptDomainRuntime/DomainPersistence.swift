import Darwin
import Foundation
import os
import RepoPromptShared

struct DomainPendingSave: Codable {
    let operationID: UUID
    let documentDigest: String
}

struct DomainWorkingJournal: Codable {
    static let schemaVersion = 1

    let version: Int
    let workspaceID: UUID
    let fileURL: URL
    let revisions: DomainRevisionState
    let savedDigest: String
    let workingDocument: Data?
    let contextRevisions: [UUID: DomainRevisionState]
    let contextDigests: [UUID: String]
    let contextTombstones: [UUID: UInt64]
    let operations: [DomainRecordedOperation]
    let pendingSave: DomainPendingSave?
    let updatedAt: Date

    init(
        workspaceID: UUID,
        fileURL: URL,
        revisions: DomainRevisionState,
        savedDigest: String,
        workingDocument: Data?,
        contextRevisions: [UUID: DomainRevisionState],
        contextDigests: [UUID: String],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        pendingSave: DomainPendingSave? = nil,
        updatedAt: Date
    ) {
        version = Self.schemaVersion
        self.workspaceID = workspaceID
        self.fileURL = fileURL
        self.revisions = revisions
        self.savedDigest = savedDigest
        self.workingDocument = workingDocument
        self.contextRevisions = contextRevisions
        self.contextDigests = contextDigests
        self.contextTombstones = contextTombstones
        self.operations = operations
        self.pendingSave = pendingSave
        self.updatedAt = updatedAt
    }
}

struct DomainSavedRevisionRecord: Codable {
    static let schemaVersion = 1

    let version: Int
    let workspaceID: UUID
    let savedRevision: UInt64
    let documentDigest: String
    let operationID: UUID
    let updatedAt: Date

    init(workspaceID: UUID, savedRevision: UInt64, documentDigest: String, operationID: UUID, updatedAt: Date) {
        version = Self.schemaVersion
        self.workspaceID = workspaceID
        self.savedRevision = savedRevision
        self.documentDigest = documentDigest
        self.operationID = operationID
        self.updatedAt = updatedAt
    }
}

struct DomainDeletionTombstone: Codable {
    static let schemaVersion = 1

    let version: Int
    let workspaceID: UUID
    let fileURL: URL
    let operation: DomainRecordedOperation
    let deletedAt: Date

    init(workspaceID: UUID, fileURL: URL, operation: DomainRecordedOperation, deletedAt: Date) {
        version = Self.schemaVersion
        self.workspaceID = workspaceID
        self.fileURL = fileURL
        self.operation = operation
        self.deletedAt = deletedAt
    }
}

struct DomainFileMetadata: Equatable {
    let exists: Bool
    let byteCount: UInt64
    let modificationNanoseconds: Int64
    let fileSystemNumber: UInt64
    let fileNumber: UInt64

    static let missing = DomainFileMetadata(
        exists: false,
        byteCount: 0,
        modificationNanoseconds: 0,
        fileSystemNumber: 0,
        fileNumber: 0
    )
}

enum DomainExternalDocumentProbe {
    case unchanged(DomainFileMetadata)
    case changed(DomainWorkspaceDocument, DomainFileMetadata)
    case missing(DomainFileMetadata)
    case invalid(DomainFileMetadata)
    case cancelled
}

struct DomainPersistenceBootstrap {
    struct Workspace {
        let document: DomainWorkspaceDocument
        let savedDigest: String
        let revisions: DomainRevisionState
        let contextRevisions: [UUID: DomainRevisionState]
        let contextTombstones: [UUID: UInt64]
        let operations: [DomainRecordedOperation]
        let health: DomainAuthorityHealth
        let fileMetadata: DomainFileMetadata
    }

    struct UnavailableWorkspace {
        let workspaceID: UUID
        let fileURL: URL
        let reason: String
        let fileMetadata: DomainFileMetadata
    }

    let workspaces: [Workspace]
    let unavailableWorkspaces: [UnavailableWorkspace]
    let deletedOperations: [DomainRecordedOperation]
    let deletedWorkspaceIDs: Set<UUID>
    let health: DomainAuthorityHealth
    let catalogRevision: UInt64
}

struct DomainPersistenceWorkspaceRefresh {
    let workspace: DomainPersistenceBootstrap.Workspace?
    let workspaceIsDeleted: Bool
    let health: DomainAuthorityHealth
    let catalogRevision: UInt64
}

struct DomainPersistenceWorkingCommit {
    let journal: DomainWorkingJournal
    let catalogRevision: UInt64
}

struct DomainPersistenceSavedCommit {
    let journal: DomainWorkingJournal
    let catalogRevision: UInt64
}

struct DomainPersistenceDeleteCommit {
    let catalogRevision: UInt64
    let tombstone: DomainDeletionTombstone
    let artifactCleanupWarnings: [String]
}

enum DomainPersistenceError: Error, Equatable {
    case stateConflict(expected: UInt64, actual: UInt64)
    case externalDocumentConflict
    case futureJournal(Int)
    case corruptJournal
    case operationIDCollision
    case invalidWorkspaceDocument(reason: String)
    case writeFailed(String)
    case lockTimedOut
    case cancelled
}

package struct DomainPersistenceDataSnapshot: Sendable {
    package let data: Data?
    package let digest: String?

    package init(data: Data?) {
        self.data = data
        digest = data.map(DomainContentDigest.sha256)
    }
}

private final class DomainBlockingCancellation: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    func cancel() {
        state.withLock { $0 = true }
    }

    func check() throws {
        if state.withLock({ $0 }) {
            throw DomainPersistenceError.cancelled
        }
    }
}

private enum DomainBlockingIO {
    static func run<T: Sendable>(
        qos: DispatchQoS.QoSClass = .utility,
        _ operation: @escaping @Sendable (DomainBlockingCancellation) throws -> T
    ) async throws -> T {
        let cancellation = DomainBlockingCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: qos).async {
                    do {
                        try cancellation.check()
                        try continuation.resume(returning: operation(cancellation))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

package struct DomainPersistenceCoordinator {
    private struct RuntimeWorkspaceCatalog: Codable {
        static let schemaVersion = 1

        struct Entry: Codable, Equatable {
            let workspaceID: UUID
            let fileURL: URL
        }

        let version: Int
        let revision: UInt64
        let entries: [Entry]
        let deletions: [DomainDeletionTombstone]?
        let updatedAt: Date

        init(
            version: Int,
            revision: UInt64,
            entries: [Entry],
            deletions: [DomainDeletionTombstone] = [],
            updatedAt: Date
        ) {
            self.version = version
            self.revision = revision
            self.entries = entries
            self.deletions = deletions
            self.updatedAt = updatedAt
        }
    }

    private struct LegacyWorkspaceIndexEntry: Codable {
        let id: UUID
        let name: String
        let customStoragePath: URL?
        let isSystemWorkspace: Bool
        let isHiddenInMenus: Bool
    }

    private struct RuntimePolicyDocument: Codable {
        static let schemaVersion = 1
        let version: Int
        let profileIdentifier: String
        let legacyDefaultsPreserved: Bool
        let rollbackDirectoryName: String
        let migratedAt: Date
    }

    private struct RollbackManifest: Codable {
        static let schemaVersion = 1
        struct Artifact: Codable {
            let relativePath: String
            let digest: String
        }

        let version: Int
        let profileIdentifier: String
        let runtimeID: UUID
        let runtimeGeneration: UInt64
        let createdAt: Date
        let artifacts: [Artifact]
        let legacyDefaultKeys: [String]
    }

    private let configuration: DomainRuntimeConfiguration
    private let runtimeRoot: URL
    private let identity: DomainRuntimeIdentity
    private var cancellation: DomainBlockingCancellation?
    #if DEBUG
        /// Runs in `loadWorkspace` after the file was read, before the journal is.
        var testBeforeReadingTheJournal: (@Sendable () -> Void)?
    #endif

    package init(
        configuration: DomainRuntimeConfiguration,
        identity: DomainRuntimeIdentity
    ) {
        self.configuration = configuration
        runtimeRoot = DomainRuntimeConfiguration.runtimeRootDirectory(
            storageDirectory: configuration.storageDirectory,
            profileIdentifier: configuration.profileIdentifier
        )
        self.identity = identity
    }

    private var fileManager: FileManager {
        .default
    }

    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private var decoder: JSONDecoder {
        JSONDecoder()
    }

    private func blockingWorker(_ cancellation: DomainBlockingCancellation) -> Self {
        var worker = self
        worker.cancellation = cancellation
        return worker
    }

    /// Writers create missing lock files, so check the location before opening one.
    private func withLock<T>(at url: URL, _ body: () throws -> T) throws -> T {
        try requireProfileOwnedFile(url)
        return try DomainPersistenceLock.withLock(
            at: url,
            cancellation: cancellation,
            body
        )
    }

    private var workspaceRoot: URL {
        configuration.workspaceStorageDirectory
    }

    private func stateDirectory(_ directory: DomainRuntimeStateDirectory) -> URL {
        runtimeRoot.appendingPathComponent(directory.rawValue, isDirectory: true)
    }

    private var journalDirectory: URL { stateDirectory(.workingJournals) }
    private var revisionDirectory: URL { stateDirectory(.revisions) }
    private var deletionDirectory: URL { stateDirectory(.deletionTombstones) }
    private var lockDirectory: URL { stateDirectory(.locks) }
    private var settingsDirectory: URL { stateDirectory(.settings) }
    private var rollbackRoot: URL { stateDirectory(.rollback) }
    private func stateFileURL(_ file: DomainRuntimeStateFile) -> URL {
        DomainRuntimeConfiguration.stateFileURL(file, runtimeRoot: runtimeRoot)
    }

    private var policyURL: URL { stateFileURL(.runtimePolicy) }
    private var protectedMutationPolicyURL: URL { stateFileURL(.protectedMutations) }
    private var protectedMutationPolicyLockURL: URL {
        lockDirectory.appendingPathComponent("protected-mutations.lock")
    }
    private var protectedMutationJournalURL: URL { stateFileURL(.protectedMutationJournal) }
    private var protectedMutationJournalLockURL: URL {
        lockDirectory.appendingPathComponent("protected-mutation-journal.lock")
    }
    private var agentSessionMetadataURL: URL { stateFileURL(.agentSessions) }
    private var agentSessionMetadataLockURL: URL {
        lockDirectory.appendingPathComponent("agent-sessions.lock")
    }
    private var directSettingsURL: URL { stateFileURL(.directSettings) }
    private var directSettingsLockURL: URL {
        lockDirectory.appendingPathComponent("direct-settings.lock")
    }
    private var agentWorktreeBindingsURL: URL { stateFileURL(.agentWorktreeBindings) }
    private var agentWorktreeBindingsLockURL: URL {
        lockDirectory.appendingPathComponent("agent-worktree-bindings.lock")
    }
    private var legacyAgentSessionMetadataURL: URL {
        DomainRuntimeConfiguration.runtimeVersionDirectory(storageDirectory: configuration.storageDirectory)
            .appendingPathComponent(DomainRuntimeStateFile.agentSessions.rawValue)
    }
    private var catalogURL: URL { stateFileURL(.catalog) }
    private var indexURL: URL {
        workspaceRoot.appendingPathComponent(DomainRuntimeConfiguration.legacyWorkspaceIndexFileName)
    }

    private static let workspaceStorageBoundaryViolation = "workspace_storage_boundary_violation"

    private static func isWorkspaceStorageBoundaryViolation(_ error: Error) -> Bool {
        (error as? DomainPersistenceError)
            == .invalidWorkspaceDocument(reason: workspaceStorageBoundaryViolation)
    }

    /// Under the boundary flag, a storage location is used only when it resolves strictly inside
    /// `root`; with enforcement off every location is admitted without a containment inspection.
    private func admitsStorageLocation(_ location: URL, within root: URL) -> Bool {
        guard configuration.enforcesWorkspaceStorageBoundary else { return true }
        return MCPFilesystemPathContainment.resolvesStrictlyInside(location, root: root)
    }

    /// Catalog, index, and journal metadata carry absolute workspace URLs that a base-directory
    /// change cannot constrain. Under the boundary flag, a decoded backing URL is followed only
    /// when it resolves strictly inside the configured workspace storage directory.
    private func admitsWorkspaceBacking(_ fileURL: URL) -> Bool {
        admitsStorageLocation(fileURL, within: workspaceRoot)
    }

    private func requireWorkspaceStorageBoundary(_ fileURLs: [URL]) throws {
        guard fileURLs.allSatisfy(admitsWorkspaceBacking) else {
            throw DomainPersistenceError.invalidWorkspaceDocument(
                reason: Self.workspaceStorageBoundaryViolation
            )
        }
    }

    /// Under the boundary flag, a per-workspace runtime file (journal, revision, tombstone, or
    /// lock) is used only when it resolves inside the profile. Fixed runtime files and directories
    /// are validated before the runtime starts; these names are only known per workspace.
    private func requireProfileOwnedFile(_ url: URL) throws {
        guard admitsStorageLocation(url, within: configuration.storageDirectory) else {
            throw DomainPersistenceError.invalidWorkspaceDocument(reason: Self.workspaceStorageBoundaryViolation)
        }
    }

    private func journalURL(_ workspaceID: UUID) -> URL {
        journalDirectory.appendingPathComponent("\(workspaceID.uuidString).json")
    }

    private func revisionURL(_ workspaceID: UUID) -> URL {
        revisionDirectory.appendingPathComponent("\(workspaceID.uuidString).json")
    }

    private func deletionURL(_ workspaceID: UUID) -> URL {
        deletionDirectory.appendingPathComponent("\(workspaceID.uuidString).json")
    }

    private func lockURL(_ workspaceID: UUID) -> URL {
        lockDirectory.appendingPathComponent("workspace-\(workspaceID.uuidString).lock")
    }

    func bootstrap() async -> DomainPersistenceBootstrap {
        do {
            // Launch waits for this work, and at utility priority a busy Mac can hold it back for 20 seconds.
            return try await DomainBlockingIO.run(qos: .userInitiated) { cancellation in
                try cancellation.check()
                return blockingWorker(cancellation).bootstrapBlocking()
            }
        } catch {
            return DomainPersistenceBootstrap(
                workspaces: [],
                unavailableWorkspaces: [],
                deletedOperations: [],
                deletedWorkspaceIDs: [],
                health: .degradedReadOnly(reason: "bootstrap_cancelled"),
                catalogRevision: 0
            )
        }
    }

    package func loadProtectedMutationPolicyData() async throws -> Data? {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            guard worker.fileManager.fileExists(atPath: worker.protectedMutationPolicyURL.path) else {
                return nil
            }
            return try Data(contentsOf: worker.protectedMutationPolicyURL)
        }
    }

    package func compareAndSwapProtectedMutationPolicyData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.protectedMutationPolicyLockURL) {
                try cancellation.check()
                let currentData = try? Data(contentsOf: worker.protectedMutationPolicyURL)
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try DomainPersistenceLock.atomicWrite(data, to: worker.protectedMutationPolicyURL)
            }
        }
    }

    package func loadProtectedMutationJournalData() async throws -> Data? {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            guard worker.fileManager.fileExists(atPath: worker.protectedMutationJournalURL.path) else {
                return nil
            }
            return try Data(contentsOf: worker.protectedMutationJournalURL)
        }
    }

    package func compareAndSwapProtectedMutationJournalData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.protectedMutationJournalLockURL) {
                try cancellation.check()
                let currentData = try? Data(contentsOf: worker.protectedMutationJournalURL)
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try DomainPersistenceLock.atomicWrite(data, to: worker.protectedMutationJournalURL)
            }
        }
    }

    package func loadDirectSettingsData() async throws -> DomainPersistenceDataSnapshot {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            let data = worker.fileManager.fileExists(atPath: worker.directSettingsURL.path)
                ? try Data(contentsOf: worker.directSettingsURL)
                : nil
            return DomainPersistenceDataSnapshot(data: data)
        }
    }

    package func compareAndSwapDirectSettingsData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.directSettingsLockURL) {
                try cancellation.check()
                let currentData = worker.fileManager.fileExists(atPath: worker.directSettingsURL.path)
                    ? try Data(contentsOf: worker.directSettingsURL)
                    : nil
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try DomainPersistenceLock.atomicWrite(data, to: worker.directSettingsURL)
            }
        }
    }

    package func loadAgentWorktreeBindingsData() async throws -> DomainPersistenceDataSnapshot {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            let data = worker.fileManager.fileExists(atPath: worker.agentWorktreeBindingsURL.path)
                ? try Data(contentsOf: worker.agentWorktreeBindingsURL)
                : nil
            return DomainPersistenceDataSnapshot(data: data)
        }
    }

    package func compareAndSwapAgentWorktreeBindingsData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.agentWorktreeBindingsLockURL) {
                try cancellation.check()
                let currentData = worker.fileManager.fileExists(atPath: worker.agentWorktreeBindingsURL.path)
                    ? try Data(contentsOf: worker.agentWorktreeBindingsURL)
                    : nil
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try DomainPersistenceLock.atomicWrite(data, to: worker.agentWorktreeBindingsURL)
            }
        }
    }

    package func loadAgentSessionMetadataData() async throws -> DomainPersistenceDataSnapshot {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            let data = worker.fileManager.fileExists(atPath: worker.agentSessionMetadataURL.path)
                ? try Data(contentsOf: worker.agentSessionMetadataURL)
                : nil
            return DomainPersistenceDataSnapshot(data: data)
        }
    }

    package func loadLegacyAgentSessionMetadataData() async throws -> DomainPersistenceDataSnapshot {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            let data = worker.fileManager.fileExists(atPath: worker.legacyAgentSessionMetadataURL.path)
                ? try Data(contentsOf: worker.legacyAgentSessionMetadataURL)
                : nil
            return DomainPersistenceDataSnapshot(data: data)
        }
    }

    package func compareAndSwapAgentSessionMetadataData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.agentSessionMetadataLockURL) {
                try cancellation.check()
                let currentData = worker.fileManager.fileExists(atPath: worker.agentSessionMetadataURL.path)
                    ? try Data(contentsOf: worker.agentSessionMetadataURL)
                    : nil
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try DomainPersistenceLock.atomicWrite(data, to: worker.agentSessionMetadataURL)
            }
        }
    }

    func persistCreated(
        document: DomainWorkspaceDocument,
        expectedCatalogRevision: UInt64?,
        operationID: UUID,
        contextRevisions: [UUID: DomainRevisionState],
        operation: DomainRecordedOperation,
        now: Date
    ) async throws -> DomainPersistenceSavedCommit {
        try await DomainBlockingIO.run { cancellation in
            try blockingWorker(cancellation).persistCreatedBlocking(
                document: document,
                expectedCatalogRevision: expectedCatalogRevision,
                operationID: operationID,
                contextRevisions: contextRevisions,
                operation: operation,
                now: now
            )
        }
    }

    func repairRecoveredCreate(
        document: DomainWorkspaceDocument,
        now: Date
    ) async throws -> UInt64 {
        try await DomainBlockingIO.run { cancellation in
            try blockingWorker(cancellation).withExistingWorkspaceLocks(document: document, now: now) { revision in
                revision
            }
        }
    }

    func persistUnchanged(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        operation: DomainRecordedOperation,
        now: Date
    ) async throws -> DomainPersistenceWorkingCommit {
        try await DomainBlockingIO.run { cancellation in
            try blockingWorker(cancellation).persistUnchangedBlocking(
                document: document,
                expectedRevision: expectedRevision,
                operation: operation,
                now: now
            )
        }
    }

    func persistWorking(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        newRevision: DomainRevisionState,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operationID: UUID,
        fingerprint: String,
        requiresMatchingConsolidationLifecycle: Bool,
        now: Date
    ) async throws -> DomainPersistenceWorkingCommit {
        try await DomainBlockingIO.run { cancellation in
            try blockingWorker(cancellation).persistWorkingBlocking(
                document: document,
                expectedRevision: expectedRevision,
                newRevision: newRevision,
                contextRevisions: contextRevisions,
                contextTombstones: contextTombstones,
                operationID: operationID,
                fingerprint: fingerprint,
                requiresMatchingConsolidationLifecycle: requiresMatchingConsolidationLifecycle,
                now: now
            )
        }
    }

    func persistSaved(
        document: DomainWorkspaceDocument,
        expectedWorkingRevision: UInt64,
        operationID: UUID,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) async throws -> DomainPersistenceSavedCommit {
        try await DomainBlockingIO.run { cancellation in
            try blockingWorker(cancellation).persistSavedBlocking(
                document: document,
                expectedWorkingRevision: expectedWorkingRevision,
                operationID: operationID,
                contextRevisions: contextRevisions,
                contextTombstones: contextTombstones,
                operations: operations,
                now: now
            )
        }
    }

    func persistExternalReload(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        newRevision: UInt64,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) async throws -> DomainPersistenceSavedCommit {
        try await DomainBlockingIO.run { cancellation in
            try blockingWorker(cancellation).persistExternalReloadBlocking(
                document: document,
                expectedRevision: expectedRevision,
                newRevision: newRevision,
                contextRevisions: contextRevisions,
                contextTombstones: contextTombstones,
                operations: operations,
                now: now
            )
        }
    }

    func persistConflictRebase(
        document: DomainWorkspaceDocument,
        externalSavedDigest: String,
        expectedRevisions: DomainRevisionState,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) async throws -> DomainPersistenceWorkingCommit {
        try await DomainBlockingIO.run { cancellation in
            try blockingWorker(cancellation).persistConflictRebaseBlocking(
                document: document,
                externalSavedDigest: externalSavedDigest,
                expectedRevisions: expectedRevisions,
                contextRevisions: contextRevisions,
                contextTombstones: contextTombstones,
                operations: operations,
                now: now
            )
        }
    }

    func persistDeleted(
        document: DomainWorkspaceDocument,
        expectedWorkspaceRevision: UInt64,
        expectedCatalogRevision: UInt64?,
        operation: DomainRecordedOperation,
        now: Date
    ) async throws -> DomainPersistenceDeleteCommit {
        try await DomainBlockingIO.run { cancellation in
            try blockingWorker(cancellation).persistDeletedBlocking(
                document: document,
                expectedWorkspaceRevision: expectedWorkspaceRevision,
                expectedCatalogRevision: expectedCatalogRevision,
                operation: operation,
                now: now
            )
        }
    }

    func currentCatalogRevision() async throws -> UInt64? {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            guard worker.fileManager.fileExists(atPath: worker.catalogURL.path) else { return nil }
            let data = try Data(contentsOf: worker.catalogURL)
            let catalog = try worker.decoder.decode(RuntimeWorkspaceCatalog.self, from: data)
            guard catalog.version <= RuntimeWorkspaceCatalog.schemaVersion else {
                throw DomainPersistenceError.futureJournal(catalog.version)
            }
            return catalog.revision
        }
    }

    func externalDocument(
        for snapshot: DomainWorkspaceSnapshot,
        savedDigest: String,
        knownMetadata: DomainFileMetadata,
        qos: DispatchQoS.QoSClass = .utility
    ) async -> DomainExternalDocumentProbe {
        do {
            return try await DomainBlockingIO.run(qos: qos) { cancellation in
                try cancellation.check()
                return blockingWorker(cancellation).externalDocumentBlocking(
                    for: snapshot,
                    savedDigest: savedDigest,
                    knownMetadata: knownMetadata
                )
            }
        } catch DomainPersistenceError.cancelled {
            return .cancelled
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .invalid(knownMetadata)
        }
    }

    func reloadWorkspace(
        workspaceID: UUID,
        fileURL: URL
    ) async -> DomainPersistenceBootstrap.Workspace? {
        do {
            return try await DomainBlockingIO.run { cancellation in
                try cancellation.check()
                return try blockingWorker(cancellation).loadWorkspace(
                    workspaceID: workspaceID,
                    fileURL: fileURL
                )?.workspace
            }
        } catch {
            return nil
        }
    }

    func refreshWorkspace(
        workspaceID: UUID,
        fallbackFileURL: URL
    ) async -> DomainPersistenceWorkspaceRefresh? {
        do {
            return try await DomainBlockingIO.run { cancellation in
                try cancellation.check()
                let worker = blockingWorker(cancellation)
                // A save holds this lock for both of its writes, and a deletion for its change to the catalog, so what
                // is read here belongs together.
                return try worker.withLock(at: worker.lockURL(workspaceID)) {
                    worker.refreshWorkspaceBlocking(workspaceID: workspaceID, fallbackFileURL: fallbackFileURL)
                }
            }
        } catch DomainPersistenceError.cancelled, DomainPersistenceError.lockTimedOut {
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil,
                workspaceIsDeleted: false,
                health: .degradedReadOnly(reason: "workspace_catalog_probe_failed"),
                catalogRevision: 0
            )
        }
    }

    private func refreshWorkspaceBlocking(
        workspaceID: UUID,
        fallbackFileURL: URL
    ) -> DomainPersistenceWorkspaceRefresh {
        // One shared success/refusal path for the missing-catalog fallback and the decoded-catalog
        // refresh: an admitted backing file loads (deleted workspaces skip loading), and a refusal —
        // failed admission or a throwing load — surfaces as the boundary violation.
        func refreshResult(
            fileURL: URL,
            isDeleted: Bool,
            catalogRevision: UInt64
        ) -> DomainPersistenceWorkspaceRefresh {
            do {
                guard admitsWorkspaceBacking(fileURL) else {
                    throw DomainPersistenceError.invalidWorkspaceDocument(
                        reason: Self.workspaceStorageBoundaryViolation
                    )
                }
                return try DomainPersistenceWorkspaceRefresh(
                    workspace: isDeleted ? nil : loadWorkspace(workspaceID: workspaceID, fileURL: fileURL, alreadyLocked: true)?.workspace,
                    workspaceIsDeleted: isDeleted,
                    health: .writable,
                    catalogRevision: catalogRevision
                )
            } catch {
                return DomainPersistenceWorkspaceRefresh(
                    workspace: nil,
                    workspaceIsDeleted: isDeleted,
                    health: .degradedReadOnly(reason: Self.workspaceStorageBoundaryViolation),
                    catalogRevision: catalogRevision
                )
            }
        }
        guard let catalogData = try? Data(contentsOf: catalogURL) else {
            return refreshResult(fileURL: fallbackFileURL, isDeleted: false, catalogRevision: 0)
        }
        guard let catalog = try? decoder.decode(RuntimeWorkspaceCatalog.self, from: catalogData) else {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil,
                workspaceIsDeleted: false,
                health: .degradedReadOnly(reason: "workspace_catalog_decode_failed"),
                catalogRevision: 0
            )
        }
        guard catalog.version <= RuntimeWorkspaceCatalog.schemaVersion else {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil,
                workspaceIsDeleted: false,
                health: .degradedReadOnly(reason: "future_workspace_catalog"),
                catalogRevision: catalog.revision
            )
        }
        let isDeleted = (catalog.deletions ?? []).contains { $0.workspaceID == workspaceID }
        let matchingEntries = catalog.entries.filter { $0.workspaceID == workspaceID }
        guard matchingEntries.count <= 1 else {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil,
                workspaceIsDeleted: isDeleted,
                health: .degradedReadOnly(reason: "duplicate_workspace_catalog_id"),
                catalogRevision: catalog.revision
            )
        }
        let fileURL = matchingEntries.first?.fileURL ?? fallbackFileURL
        return refreshResult(fileURL: fileURL, isDeleted: isDeleted, catalogRevision: catalog.revision)
    }

    private func bootstrapBlocking() -> DomainPersistenceBootstrap {
        var globalHealth: DomainAuthorityHealth = .writable
        let catalog: RuntimeWorkspaceCatalog?
        if let data = try? Data(contentsOf: catalogURL) {
            do {
                let decoded = try decoder.decode(RuntimeWorkspaceCatalog.self, from: data)
                if decoded.version <= RuntimeWorkspaceCatalog.schemaVersion {
                    catalog = decoded
                } else {
                    catalog = nil
                    globalHealth = .degradedReadOnly(reason: "future_workspace_catalog")
                }
            } catch {
                catalog = nil
                globalHealth = .degradedReadOnly(reason: "workspace_catalog_decode_failed")
            }
        } else {
            catalog = nil
        }

        let deletionURLs = (try? fileManager.contentsOfDirectory(
            at: deletionDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        // A sidecar that resolves outside the profile is not read; the catalog stays read-only so
        // the deletion it might record is never undone by a later write.
        var refusesDeletionSidecar = false
        let sidecarTombstones = deletionURLs.compactMap { url -> DomainDeletionTombstone? in
            guard url.pathExtension == "json" else { return nil }
            guard (try? requireProfileOwnedFile(url)) != nil else {
                refusesDeletionSidecar = true
                return nil
            }
            guard let data = try? Data(contentsOf: url),
                  let tombstone = try? decoder.decode(DomainDeletionTombstone.self, from: data),
                  tombstone.version <= DomainDeletionTombstone.schemaVersion
            else { return nil }
            return tombstone
        }
        // The catalog remains deletion authority. When both records exist, prefer the
        // sidecar's operation outcome because cleanup status is recorded there after the
        // authoritative catalog tombstone is committed.
        let deletionTombstones = Dictionary(
            ((catalog?.deletions ?? []) + sidecarTombstones).map { ($0.workspaceID, $0) },
            uniquingKeysWith: { _, latest in latest }
        ).values.sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString }
        let deletedIDs = Set(deletionTombstones.map(\.workspaceID))

        let entries: [RuntimeWorkspaceCatalog.Entry]
        if let catalog {
            entries = catalog.entries.filter { !deletedIDs.contains($0.workspaceID) }
        } else {
            do {
                entries = try legacyCatalogEntries().filter { !deletedIDs.contains($0.workspaceID) }
            } catch {
                return DomainPersistenceBootstrap(
                    workspaces: [],
                    unavailableWorkspaces: [],
                    deletedOperations: deletionTombstones.map(\.operation),
                    deletedWorkspaceIDs: deletedIDs,
                    health: .degradedReadOnly(reason: "workspace_index_decode_failed"),
                    catalogRevision: 0
                )
            }
        }

        var loaded: [DomainPersistenceBootstrap.Workspace] = []
        var unavailable: [DomainPersistenceBootstrap.UnavailableWorkspace] = []
        var loadedIDs = Set<UUID>()
        let entriesByWorkspaceID = Dictionary(grouping: entries, by: \.workspaceID)
        let duplicateWorkspaceIDs = Set(entriesByWorkspaceID.compactMap { workspaceID, matchingEntries in
            matchingEntries.count > 1 ? workspaceID : nil
        })
        if !duplicateWorkspaceIDs.isEmpty {
            globalHealth = .degradedReadOnly(reason: "duplicate_workspace_catalog_id")
        }
        // An unsafe entry stays in the catalog and on disk; it is surfaced as unavailable and the
        // catalog becomes read-only, so it is never followed, pruned, or rewritten elsewhere.
        var violatesWorkspaceStorageBoundary = refusesDeletionSidecar
        // The shared shape of every boundary refusal that names a backing file: raise the flag and
        // report the workspace as unavailable with the caller-observed metadata.
        func recordBoundaryUnavailable(workspaceID: UUID, backingURL: URL, metadata: DomainFileMetadata) {
            violatesWorkspaceStorageBoundary = true
            unavailable.append(.init(
                workspaceID: workspaceID,
                fileURL: backingURL,
                reason: Self.workspaceStorageBoundaryViolation,
                fileMetadata: metadata
            ))
        }
        for entry in entries {
            guard loadedIDs.insert(entry.workspaceID).inserted else { continue }
            if !admitsWorkspaceBacking(entry.fileURL) {
                recordBoundaryUnavailable(workspaceID: entry.workspaceID, backingURL: entry.fileURL, metadata: .missing)
            } else if duplicateWorkspaceIDs.contains(entry.workspaceID) {
                unavailable.append(.init(
                    workspaceID: entry.workspaceID,
                    fileURL: entry.fileURL,
                    reason: "duplicate_workspace_catalog_id",
                    fileMetadata: fileMetadata(at: entry.fileURL)
                ))
            } else {
                do {
                    if let result = try loadWorkspace(workspaceID: entry.workspaceID, fileURL: entry.fileURL) {
                        loaded.append(result.workspace)
                    } else {
                        unavailable.append(.init(
                            workspaceID: entry.workspaceID,
                            fileURL: entry.fileURL,
                            reason: "workspace_document_unavailable",
                            fileMetadata: fileMetadata(at: entry.fileURL)
                        ))
                    }
                } catch {
                    recordBoundaryUnavailable(
                        workspaceID: entry.workspaceID,
                        backingURL: entry.fileURL,
                        metadata: fileMetadata(at: entry.fileURL)
                    )
                }
            }
        }

        // A crash between an atomic journal commit and catalog publication is recovered by
        // scanning only the bounded runtime-owned journal directory.
        let journalURLs = (try? fileManager.contentsOfDirectory(
            at: journalDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        for journalURL in journalURLs where journalURL.pathExtension == "json" {
            guard let workspaceID = UUID(uuidString: journalURL.deletingPathExtension().lastPathComponent),
                  !loadedIDs.contains(workspaceID),
                  !deletedIDs.contains(workspaceID)
            else { continue }
            let journal: DomainWorkingJournal
            switch loadJournal(workspaceID: workspaceID) {
            case let .success(loadedJournal?) where loadedJournal.version <= DomainWorkingJournal.schemaVersion:
                journal = loadedJournal
            case let .failure(error) where Self.isWorkspaceStorageBoundaryViolation(error):
                // The journal names no trusted backing file, so the refusal is carried by the
                // catalog's read-only health rather than an unavailable entry.
                violatesWorkspaceStorageBoundary = true
                loadedIDs.insert(workspaceID)
                continue
            case .success, .failure:
                continue
            }
            guard admitsWorkspaceBacking(journal.fileURL) else {
                recordBoundaryUnavailable(workspaceID: workspaceID, backingURL: journal.fileURL, metadata: .missing)
                loadedIDs.insert(workspaceID)
                continue
            }
            let recovered: (workspace: DomainPersistenceBootstrap.Workspace, degradedReason: String?)?
            do {
                recovered = try loadWorkspace(workspaceID: workspaceID, fileURL: journal.fileURL)
            } catch let error where Self.isWorkspaceStorageBoundaryViolation(error) {
                // A per-workspace runtime file, such as the revision record, resolves outside the
                // profile, so the workspace is reported like any cataloged boundary refusal.
                recordBoundaryUnavailable(
                    workspaceID: workspaceID,
                    backingURL: journal.fileURL,
                    metadata: fileMetadata(at: journal.fileURL)
                )
                loadedIDs.insert(workspaceID)
                continue
            } catch {
                continue
            }
            guard let result = recovered else { continue }
            loaded.append(result.workspace)
            loadedIDs.insert(workspaceID)
        }
        if violatesWorkspaceStorageBoundary {
            globalHealth = .degradedReadOnly(reason: Self.workspaceStorageBoundaryViolation)
        }

        return DomainPersistenceBootstrap(
            workspaces: loaded,
            unavailableWorkspaces: unavailable,
            deletedOperations: deletionTombstones.map(\.operation),
            deletedWorkspaceIDs: deletedIDs,
            health: globalHealth,
            catalogRevision: catalog?.revision ?? 0
        )
    }

    private func legacyCatalogEntries() throws -> [RuntimeWorkspaceCatalog.Entry] {
        guard fileManager.fileExists(atPath: indexURL.path) else { return [] }
        return try decoder.decode([LegacyWorkspaceIndexEntry].self, from: Data(contentsOf: indexURL)).map { entry in
            let fileURL = entry.customStoragePath?.appendingPathComponent("workspace.json")
                ?? workspaceRoot
                .appendingPathComponent(
                    DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id),
                    isDirectory: true
                )
                .appendingPathComponent("workspace.json")
            return RuntimeWorkspaceCatalog.Entry(workspaceID: entry.id, fileURL: fileURL)
        }
    }

    /// Throws the storage-boundary violation when the backing file, the journal's backing file,
    /// or a per-workspace runtime file resolves outside its owned root, so callers report the
    /// violation rather than load the workspace degraded or report it missing.
    private func loadWorkspace(
        workspaceID: UUID,
        fileURL: URL,
        alreadyLocked: Bool = false
    ) throws -> (workspace: DomainPersistenceBootstrap.Workspace, degradedReason: String?)? {
        try requireWorkspaceStorageBoundary([fileURL])
        // The next save replaces the revision record whether or not its contents are read here,
        // so it is checked even when a valid journal makes those contents unnecessary.
        try requireProfileOwnedFile(revisionURL(workspaceID))
        let (observedMetadata, savedBytes, journalBytes) = readWorkspaceFiles(
            workspaceID: workspaceID,
            fileURL: fileURL,
            alreadyLocked: alreadyLocked
        )
        let savedBytesDigest = savedBytes.map(DomainContentDigest.sha256)
        let savedDocument = savedBytes.flatMap {
            decodeWorkspaceDocument($0, fileURL: fileURL, expectedWorkspaceID: workspaceID)
        }
        /// Metadata is only a trusted "no external change" fast-path baseline when the
        /// on-disk bytes still match the journal's saved digest. Otherwise the first
        /// external-document probe must fall back to a full read + digest comparison,
        /// or an edit made while the runtime was down would be masked forever.
        func trustedMetadata(matching savedDigest: String) -> DomainFileMetadata {
            savedBytesDigest == savedDigest ? observedMetadata : .missing
        }
        func degradedSavedWorkspace(
            reason: String,
            journal: DomainWorkingJournal? = nil
        ) -> (workspace: DomainPersistenceBootstrap.Workspace, degradedReason: String?)? {
            guard let savedDocument else { return nil }
            let savedRevision = journal?.revisions.savedRevision ?? 0
            let revisions = DomainRevisionState(
                workingRevision: savedRevision,
                savedRevision: savedRevision,
                dirtyRevision: nil
            )
            return (.init(
                document: savedDocument,
                savedDigest: savedDocument.contentDigest,
                revisions: revisions,
                contextRevisions: Dictionary(uniqueKeysWithValues: savedDocument.metadata.contexts.map {
                    ($0.identity.contextID, revisions)
                }),
                contextTombstones: journal?.contextTombstones ?? [:],
                operations: journal?.operations ?? [],
                health: .degradedReadOnly(reason: reason),
                fileMetadata: observedMetadata
            ), reason)
        }

        guard let journalBytes else {
            return degradedSavedWorkspace(reason: "workspace_changed_during_load")
        }
        switch decodeJournal(journalBytes) {
        case let .success(journal?):
            try requireWorkspaceStorageBoundary([journal.fileURL])
            guard journal.workspaceID == workspaceID,
                  journal.fileURL.standardizedFileURL == fileURL.standardizedFileURL
            else {
                return degradedSavedWorkspace(reason: "working_journal_identity_mismatch")
            }
            guard journal.version <= DomainWorkingJournal.schemaVersion else {
                return degradedSavedWorkspace(reason: "future_working_journal")
            }
            if let recovered = resolvedPendingSave(journal, expectedWorkspaceID: workspaceID, savedBytes: savedBytes) {
                return (.init(
                    document: recovered.document,
                    savedDigest: recovered.journal.savedDigest,
                    revisions: recovered.journal.revisions,
                    contextRevisions: recovered.journal.contextRevisions,
                    contextTombstones: recovered.journal.contextTombstones,
                    operations: recovered.journal.operations,
                    health: .writable,
                    fileMetadata: trustedMetadata(matching: recovered.journal.savedDigest)
                ), nil)
            }
            if let workingBytes = journal.workingDocument {
                guard let document = decodeWorkspaceDocument(
                    workingBytes,
                    fileURL: fileURL,
                    expectedWorkspaceID: workspaceID
                ) else {
                    return degradedSavedWorkspace(
                        reason: "working_document_decode_failed",
                        journal: journal
                    )
                }
                return (.init(
                    document: document,
                    savedDigest: journal.savedDigest,
                    revisions: journal.revisions,
                    contextRevisions: journal.contextRevisions,
                    contextTombstones: journal.contextTombstones,
                    operations: journal.operations,
                    health: .writable,
                    fileMetadata: trustedMetadata(matching: journal.savedDigest)
                ), nil)
            }
            guard let savedDocument else { return nil }
            return (.init(
                document: savedDocument,
                savedDigest: journal.savedDigest,
                revisions: journal.revisions,
                contextRevisions: journal.contextRevisions,
                contextTombstones: journal.contextTombstones,
                operations: journal.operations,
                health: .writable,
                fileMetadata: trustedMetadata(matching: journal.savedDigest)
            ), nil)
        case .success(nil):
            guard let savedDocument else { return nil }
            let revisions = try loadSavedRevision(workspaceID: workspaceID, digest: savedDocument.contentDigest)
            return (.init(
                document: savedDocument,
                savedDigest: savedDocument.contentDigest,
                revisions: revisions,
                contextRevisions: Dictionary(uniqueKeysWithValues: savedDocument.metadata.contexts.map {
                    ($0.identity.contextID, revisions)
                }),
                contextTombstones: [:],
                operations: [],
                health: .writable,
                fileMetadata: observedMetadata
            ), nil)
        case let .failure(error):
            if Self.isWorkspaceStorageBoundaryViolation(error) { throw error }
            return degradedSavedWorkspace(reason: "working_journal_decode_failed")
        }
    }

    private func readWorkspaceFiles(
        workspaceID: UUID,
        fileURL: URL,
        alreadyLocked: Bool
    ) -> (DomainFileMetadata, Data?, Result<Data?, Error>?) {
        // Startup must neither create a lock file nor wait for a writer. Release before decoding either document.
        let lock = lockURL(workspaceID)
        let descriptor = !alreadyLocked && admitsStorageLocation(lock, within: configuration.storageDirectory)
            ? open(lock.path, O_RDONLY | O_CLOEXEC | O_SHLOCK | O_NONBLOCK) : -1
        defer {
            if descriptor >= 0 { close(descriptor) }
        }

        var retries = 3
        while true {
            let metadata = fileMetadata(at: fileURL)
            let saved = try? Data(contentsOf: fileURL)
            #if DEBUG
                testBeforeReadingTheJournal?()
            #endif
            let journal = readJournal(workspaceID: workspaceID)
            // A save replaces the file atomically. Without a lock, check its identity across the journal read.
            if alreadyLocked || descriptor >= 0 { return (metadata, saved, journal) }
            if metadata == fileMetadata(at: fileURL), metadata.exists || saved == nil {
                return (metadata, saved, journal)
            }
            guard retries > 0 else {
                if case .failure = journal { return (metadata, saved, journal) }
                return (metadata, saved, nil)
            }
            retries -= 1
        }
    }

    private func decodeWorkspaceDocument(
        _ bytes: Data,
        fileURL: URL,
        expectedWorkspaceID: UUID
    ) -> DomainWorkspaceDocument? {
        guard let document = try? DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: fileURL),
              document.workspaceID == expectedWorkspaceID
        else { return nil }
        return document
    }

    private func persistCreatedBlocking(
        document: DomainWorkspaceDocument,
        expectedCatalogRevision: UInt64?,
        operationID: UUID,
        contextRevisions: [UUID: DomainRevisionState],
        operation: DomainRecordedOperation,
        now: Date
    ) throws -> DomainPersistenceSavedCommit {
        // A create introduces a backing URL that no decoded metadata has vouched for yet.
        try requireWorkspaceStorageBoundary([document.fileURL])
        try ensureLazyMigration(now: now)
        return try withLock(at: lockDirectory.appendingPathComponent("workspace-catalog.lock")) {
            let currentCatalog = try loadCurrentCatalog(now: now)
            if let expectedCatalogRevision,
               expectedCatalogRevision != currentCatalog.revision
            {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedCatalogRevision,
                    actual: currentCatalog.revision
                )
            }
            guard !currentCatalog.entries.contains(where: {
                $0.workspaceID == document.workspaceID
            }) else {
                throw DomainPersistenceError.stateConflict(expected: 0, actual: 1)
            }

            let cleanRevisions = DomainRevisionState(
                workingRevision: 1,
                savedRevision: 1,
                dirtyRevision: nil
            )
            let journal = try withLock(at: lockURL(document.workspaceID)) {
                // A create writes the revision record and removes any prior deletion record, so
                // both are checked before anything is committed; the journal is checked as it is
                // read below.
                try requireProfileOwnedFile(revisionURL(document.workspaceID))
                try requireProfileOwnedFile(deletionURL(document.workspaceID))
                switch loadJournal(workspaceID: document.workspaceID) {
                case let .success(existing?):
                    throw DomainPersistenceError.stateConflict(
                        expected: 0,
                        actual: existing.revisions.workingRevision
                    )
                case let .failure(error) where Self.isWorkspaceStorageBoundaryViolation(error):
                    throw error
                case .success(nil), .failure:
                    break
                }
                guard !fileManager.fileExists(atPath: document.fileURL.path) else {
                    throw DomainPersistenceError.stateConflict(expected: 0, actual: 1)
                }
                let pendingRevisions = DomainRevisionState(
                    workingRevision: 1,
                    savedRevision: 0,
                    dirtyRevision: 1
                )
                let pending = DomainWorkingJournal(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL,
                    revisions: pendingRevisions,
                    savedDigest: DomainContentDigest.sha256(Data()),
                    workingDocument: document.documentBytes,
                    contextRevisions: contextRevisions,
                    contextDigests: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                        ($0.identity.contextID, $0.contentDigest)
                    }),
                    contextTombstones: [:],
                    operations: [operation],
                    pendingSave: DomainPendingSave(
                        operationID: operationID,
                        documentDigest: document.contentDigest
                    ),
                    updatedAt: now
                )
                try DomainPersistenceLock.atomicWrite(
                    encoder.encode(pending),
                    to: journalURL(document.workspaceID)
                )
                try DomainPersistenceLock.atomicWrite(document.documentBytes, to: document.fileURL)
                let committed = DomainWorkingJournal(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL,
                    revisions: cleanRevisions,
                    savedDigest: document.contentDigest,
                    workingDocument: nil,
                    contextRevisions: contextRevisions.mapValues { state in
                        DomainRevisionState(
                            workingRevision: state.workingRevision,
                            savedRevision: state.workingRevision,
                            dirtyRevision: nil
                        )
                    },
                    contextDigests: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                        ($0.identity.contextID, $0.contentDigest)
                    }),
                    contextTombstones: [:],
                    operations: [operation],
                    updatedAt: now
                )
                try DomainPersistenceLock.atomicWrite(
                    encoder.encode(committed),
                    to: journalURL(document.workspaceID)
                )
                try DomainPersistenceLock.atomicWrite(
                    encoder.encode(DomainSavedRevisionRecord(
                        workspaceID: document.workspaceID,
                        savedRevision: 1,
                        documentDigest: document.contentDigest,
                        operationID: operationID,
                        updatedAt: now
                    )),
                    to: revisionURL(document.workspaceID)
                )
                return committed
            }

            var entries = currentCatalog.entries.filter {
                $0.workspaceID != document.workspaceID
            }
            entries.append(.init(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL
            ))
            let nextCatalog = RuntimeWorkspaceCatalog(
                version: RuntimeWorkspaceCatalog.schemaVersion,
                revision: currentCatalog.revision &+ 1,
                entries: entries.sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString },
                deletions: (currentCatalog.deletions ?? []).filter {
                    $0.workspaceID != document.workspaceID
                },
                updatedAt: now
            )
            do {
                let priorDeletionURL = deletionURL(document.workspaceID)
                if fileManager.fileExists(atPath: priorDeletionURL.path) {
                    // Remove the crash-recovery sidecar before publishing recreated identity. If
                    // catalog publication then fails, the still-authoritative catalog tombstone
                    // continues to suppress the workspace; a stale sidecar can never suppress a
                    // successfully recreated identity on the next launch.
                    try fileManager.removeItem(at: priorDeletionURL)
                }
                try DomainPersistenceLock.atomicWrite(encoder.encode(nextCatalog), to: catalogURL)
            } catch {
                // Catalog publication is the create authority point. Roll back the earlier
                // intent/document artifacts when publication fails in-process; a process crash
                // is instead recovered from the create-marked journal on the next mutation.
                try? fileManager.removeItem(at: journalURL(document.workspaceID))
                try? fileManager.removeItem(at: revisionURL(document.workspaceID))
                try? fileManager.removeItem(at: document.fileURL)
                throw error
            }
            return DomainPersistenceSavedCommit(
                journal: journal,
                catalogRevision: nextCatalog.revision
            )
        }
    }

    private func persistUnchangedBlocking(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        operation: DomainRecordedOperation,
        now: Date
    ) throws -> DomainPersistenceWorkingCommit {
        try ensureLazyMigration(now: now)
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            let durable = try readCurrentJournalOrSeed(document: document)
            guard durable.revisions.workingRevision == expectedRevision else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedRevision,
                    actual: durable.revisions.workingRevision
                )
            }
            let journal = DomainWorkingJournal(
                workspaceID: durable.workspaceID,
                fileURL: durable.fileURL,
                revisions: durable.revisions,
                savedDigest: durable.savedDigest,
                workingDocument: durable.workingDocument,
                contextRevisions: durable.contextRevisions,
                contextDigests: durable.contextDigests,
                contextTombstones: durable.contextTombstones,
                operations: Self.trimmedOperations(durable.operations + [operation], now: now),
                pendingSave: durable.pendingSave,
                updatedAt: now
            )
            try DomainPersistenceLock.atomicWrite(encoder.encode(journal), to: journalURL(document.workspaceID))
            return DomainPersistenceWorkingCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func persistWorkingBlocking(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        newRevision: DomainRevisionState,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operationID: UUID,
        fingerprint: String,
        requiresMatchingConsolidationLifecycle: Bool,
        now: Date
    ) throws -> DomainPersistenceWorkingCommit {
        try ensureLazyMigration(now: now)
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            let durable = try readCurrentJournalOrSeed(document: document)
            guard durable.revisions.workingRevision == expectedRevision else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedRevision,
                    actual: durable.revisions.workingRevision
                )
            }
            if requiresMatchingConsolidationLifecycle {
                try requireConsolidationLifecycleMatch(document: document, durable: durable)
            }
            // A save can advance the saved revision while leaving the expected working revision unchanged.
            let revisions = DomainRevisionState(
                workingRevision: newRevision.workingRevision,
                savedRevision: durable.revisions.savedRevision,
                dirtyRevision: newRevision.dirtyRevision
            )
            var contexts = contextRevisions
            if revisions.savedRevision != newRevision.savedRevision {
                for (id, saved) in durable.contextRevisions {
                    guard let current = contexts[id] else { continue }
                    contexts[id] = current.workingRevision == saved.workingRevision ? saved : DomainRevisionState(
                        workingRevision: current.workingRevision,
                        savedRevision: saved.savedRevision,
                        dirtyRevision: current.dirtyRevision
                    )
                }
            }
            let outcome = DomainCommandOutcome(
                operationID: operationID,
                disposition: .applied,
                before: durable.revisions,
                after: revisions,
                catalogRevision: catalogRevision,
                resultingDigest: document.contentDigest
            )
            let operation = DomainRecordedOperation(fingerprint: fingerprint, recordedAt: now, outcome: outcome)
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: revisions,
                savedDigest: durable.savedDigest,
                workingDocument: newRevision.dirtyRevision == nil ? nil : document.documentBytes,
                contextRevisions: contexts,
                contextDigests: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                    ($0.identity.contextID, $0.contentDigest)
                }),
                contextTombstones: contextTombstones,
                operations: Self.trimmedOperations(durable.operations + [operation], now: now),
                updatedAt: now
            )
            try DomainPersistenceLock.atomicWrite(encoder.encode(journal), to: journalURL(document.workspaceID))
            return DomainPersistenceWorkingCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    /// Whether there is no file, and a save could create it together with the workspace's folder. A file in a folder
    /// without permission or on a disk that is gone isn't missing, because nobody knows what it holds.
    package static func isMissing(_ file: URL) -> Bool {
        access(file.path, F_OK) != 0 && errno == ENOENT && access(file.deletingLastPathComponent().deletingLastPathComponent().path, W_OK) == 0
    }

    private func requireConsolidationLifecycleMatch(
        document: DomainWorkspaceDocument,
        durable: DomainWorkingJournal
    ) throws {
        // Without a file, only the journal shows whether the workspace was merged. The next save writes the file again.
        let hasFile = !Self.isMissing(document.fileURL)
        guard let savedBytes = hasFile ? (try? Data(contentsOf: document.fileURL)) : durable.workingDocument,
              let savedDocument = try? DomainWorkspaceDocument.decode(
                  documentBytes: savedBytes,
                  fileURL: document.fileURL
              ),
              let workingDocument = try? DomainWorkspaceDocument.decode(
                  documentBytes: durable.workingDocument ?? savedBytes,
                  fileURL: document.fileURL
              ),
              savedDocument.workspaceID == document.workspaceID,
              workingDocument.workspaceID == document.workspaceID,
              savedDocument.metadata.consolidatedIntoWorkspaceID
              == document.metadata.consolidatedIntoWorkspaceID,
              workingDocument.metadata.consolidatedIntoWorkspaceID
              == document.metadata.consolidatedIntoWorkspaceID
        else {
            throw DomainPersistenceError.stateConflict(
                expected: durable.revisions.workingRevision,
                actual: durable.revisions.workingRevision
            )
        }
    }

    private func persistSavedBlocking(
        document: DomainWorkspaceDocument,
        expectedWorkingRevision: UInt64,
        operationID: UUID,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) throws -> DomainPersistenceSavedCommit {
        try ensureLazyMigration(now: now)
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            let durable = try readCurrentJournalOrSeed(document: document)
            guard durable.revisions.workingRevision == expectedWorkingRevision else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedWorkingRevision,
                    actual: durable.revisions.workingRevision
                )
            }
            let diskBytes = try? Data(contentsOf: document.fileURL)
            if let diskBytes {
                let diskDigest = DomainContentDigest.sha256(diskBytes)
                guard diskDigest == durable.savedDigest || diskDigest == document.contentDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
            }
            let cleanRevisions = DomainRevisionState(
                workingRevision: durable.revisions.workingRevision,
                savedRevision: durable.revisions.workingRevision,
                dirtyRevision: nil
            )
            let pendingJournal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: durable.revisions,
                savedDigest: durable.savedDigest,
                workingDocument: document.documentBytes,
                contextRevisions: contextRevisions,
                contextDigests: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                    ($0.identity.contextID, $0.contentDigest)
                }),
                contextTombstones: contextTombstones,
                operations: Self.trimmedOperations(operations, now: now),
                pendingSave: DomainPendingSave(
                    operationID: operationID,
                    documentDigest: document.contentDigest
                ),
                updatedAt: now
            )
            try DomainPersistenceLock.atomicWrite(
                encoder.encode(pendingJournal),
                to: journalURL(document.workspaceID)
            )
            // Without its bytes, no file was checked above. If there is one now, it stays, and the next save checks it.
            try DomainPersistenceLock.atomicWrite(document.documentBytes, to: document.fileURL, replacesFile: diskBytes != nil)
            let revision = DomainSavedRevisionRecord(
                workspaceID: document.workspaceID,
                savedRevision: cleanRevisions.savedRevision,
                documentDigest: document.contentDigest,
                operationID: operationID,
                updatedAt: now
            )
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: cleanRevisions,
                savedDigest: document.contentDigest,
                workingDocument: nil,
                contextRevisions: contextRevisions.mapValues { state in
                    DomainRevisionState(
                        workingRevision: state.workingRevision,
                        savedRevision: state.workingRevision,
                        dirtyRevision: nil
                    )
                },
                contextDigests: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                    ($0.identity.contextID, $0.contentDigest)
                }),
                contextTombstones: contextTombstones,
                operations: Self.trimmedOperations(operations, now: now),
                updatedAt: now
            )
            // The saved document is the authority point. Final sidecars are recoverable from
            // the pending journal plus document digest, so a post-document sidecar failure must
            // not report a false failed commit to a retrying caller.
            do {
                try DomainPersistenceLock.atomicWrite(encoder.encode(journal), to: journalURL(document.workspaceID))
                try DomainPersistenceLock.atomicWrite(encoder.encode(revision), to: revisionURL(document.workspaceID))
            } catch {
                // Leave the durable pending journal in place. resolvedPendingSave(_:) presents
                // and persists the same clean revision on the next load/mutation.
            }
            return DomainPersistenceSavedCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func persistExternalReloadBlocking(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        newRevision: UInt64,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) throws -> DomainPersistenceSavedCommit {
        try ensureLazyMigration(now: now)
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            let current = try readCurrentJournalOrSeed(document: document)
            guard current.revisions.workingRevision == expectedRevision else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedRevision,
                    actual: current.revisions.workingRevision
                )
            }
            let revisions = DomainRevisionState(
                workingRevision: newRevision,
                savedRevision: newRevision,
                dirtyRevision: nil
            )
            let operationID = UUID()
            let revisionRecord = DomainSavedRevisionRecord(
                workspaceID: document.workspaceID,
                savedRevision: newRevision,
                documentDigest: document.contentDigest,
                operationID: operationID,
                updatedAt: now
            )
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: revisions,
                savedDigest: document.contentDigest,
                workingDocument: nil,
                contextRevisions: contextRevisions.mapValues { state in
                    DomainRevisionState(
                        workingRevision: state.workingRevision,
                        savedRevision: state.workingRevision,
                        dirtyRevision: nil
                    )
                },
                contextDigests: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                    ($0.identity.contextID, $0.contentDigest)
                }),
                contextTombstones: contextTombstones,
                operations: Self.trimmedOperations(operations, now: now),
                updatedAt: now
            )
            try DomainPersistenceLock.atomicWrite(encoder.encode(journal), to: journalURL(document.workspaceID))
            try DomainPersistenceLock.atomicWrite(
                encoder.encode(revisionRecord),
                to: revisionURL(document.workspaceID)
            )
            return DomainPersistenceSavedCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func persistConflictRebaseBlocking(
        document: DomainWorkspaceDocument,
        externalSavedDigest: String,
        expectedRevisions: DomainRevisionState,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) throws -> DomainPersistenceWorkingCommit {
        try ensureLazyMigration(now: now)
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            let current = try readCurrentJournalOrSeed(document: document)
            guard current.revisions == expectedRevisions else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedRevisions.workingRevision,
                    actual: current.revisions.workingRevision
                )
            }
            guard let externalBytes = try? Data(contentsOf: document.fileURL),
                  DomainContentDigest.sha256(externalBytes) == externalSavedDigest
            else {
                throw DomainPersistenceError.externalDocumentConflict
            }
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: expectedRevisions,
                savedDigest: externalSavedDigest,
                workingDocument: expectedRevisions.dirtyRevision == nil ? nil : document.documentBytes,
                contextRevisions: contextRevisions,
                contextDigests: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                    ($0.identity.contextID, $0.contentDigest)
                }),
                contextTombstones: contextTombstones,
                operations: Self.trimmedOperations(operations, now: now),
                updatedAt: now
            )
            try DomainPersistenceLock.atomicWrite(encoder.encode(journal), to: journalURL(document.workspaceID))
            return DomainPersistenceWorkingCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func persistDeletedBlocking(
        document: DomainWorkspaceDocument,
        expectedWorkspaceRevision: UInt64,
        expectedCatalogRevision: UInt64?,
        operation: DomainRecordedOperation,
        now: Date
    ) throws -> DomainPersistenceDeleteCommit {
        try ensureLazyMigration(now: now)
        return try withLock(at: lockDirectory.appendingPathComponent("workspace-catalog.lock")) {
            let currentCatalog = try loadCurrentCatalog(now: now)
            if let expectedCatalogRevision,
               expectedCatalogRevision != currentCatalog.revision
            {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedCatalogRevision,
                    actual: currentCatalog.revision
                )
            }
            return try withLock(at: lockURL(document.workspaceID)) {
                let current = try readCurrentJournalOrSeed(document: document)
                // The deletion record is written after the catalog commit, so it is checked first.
                try requireProfileOwnedFile(deletionURL(document.workspaceID))
                guard current.revisions.workingRevision == expectedWorkspaceRevision else {
                    throw DomainPersistenceError.stateConflict(
                        expected: expectedWorkspaceRevision,
                        actual: current.revisions.workingRevision
                    )
                }
                let tombstone = DomainDeletionTombstone(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL,
                    operation: operation,
                    deletedAt: now
                )
                let entries = currentCatalog.entries.filter {
                    $0.workspaceID != document.workspaceID
                }
                var deletions = (currentCatalog.deletions ?? []).filter {
                    $0.workspaceID != document.workspaceID
                }
                deletions.append(tombstone)
                let next = RuntimeWorkspaceCatalog(
                    version: RuntimeWorkspaceCatalog.schemaVersion,
                    revision: currentCatalog.revision &+ 1,
                    entries: entries,
                    deletions: deletions,
                    updatedAt: now
                )
                // Catalog deletion is the crash-safe authority point. The sidecar and artifact
                // cleanup follow while both identity and workspace locks remain held.
                try DomainPersistenceLock.atomicWrite(encoder.encode(next), to: catalogURL)
                var artifactCleanupWarnings = [String]()
                // The catalog embeds the full tombstone. Its sidecar is a recoverable
                // convenience and cannot turn an already-authoritative delete into failure.
                do {
                    try DomainPersistenceLock.atomicWrite(
                        encoder.encode(tombstone),
                        to: deletionURL(document.workspaceID)
                    )
                } catch {
                    artifactCleanupWarnings.append("deletion sidecar: \(error.localizedDescription)")
                }
                if let warning = removeDeletedArtifact(
                    at: journalURL(document.workspaceID),
                    label: "working journal"
                ) {
                    artifactCleanupWarnings.append(warning)
                }
                if let warning = removeDeletedArtifact(
                    at: revisionURL(document.workspaceID),
                    label: "revision sidecar"
                ) {
                    artifactCleanupWarnings.append(warning)
                }
                if let warning = removeDeletedArtifact(
                    at: document.fileURL,
                    label: "workspace document"
                ) {
                    artifactCleanupWarnings.append(warning)
                }
                artifactCleanupWarnings.append(contentsOf: finalizeDeletedWorkspaceArtifacts(document))

                var recordedTombstone = tombstone
                if !artifactCleanupWarnings.isEmpty {
                    recordedTombstone = tombstoneRecordingCleanupWarnings(
                        tombstone,
                        warnings: artifactCleanupWarnings
                    )
                    do {
                        try DomainPersistenceLock.atomicWrite(
                            encoder.encode(recordedTombstone),
                            to: deletionURL(document.workspaceID)
                        )
                    } catch {
                        artifactCleanupWarnings.append("cleanup status sidecar: \(error.localizedDescription)")
                        recordedTombstone = tombstoneRecordingCleanupWarnings(
                            tombstone,
                            warnings: artifactCleanupWarnings
                        )
                    }
                }
                return DomainPersistenceDeleteCommit(
                    catalogRevision: next.revision,
                    tombstone: recordedTombstone,
                    artifactCleanupWarnings: artifactCleanupWarnings
                )
            }
        }
    }

    private func tombstoneRecordingCleanupWarnings(
        _ tombstone: DomainDeletionTombstone,
        warnings: [String]
    ) -> DomainDeletionTombstone {
        let operation = tombstone.operation
        let outcome = DomainCommandOutcome(
            operationID: operation.operationID,
            disposition: operation.disposition,
            before: operation.before,
            after: operation.after,
            catalogRevision: operation.catalogRevision,
            resultingDigest: operation.resultingDigest,
            errorCode: operation.errorCode,
            diagnostic: "artifact_cleanup_incomplete: \(warnings.joined(separator: "; "))"
        )
        return DomainDeletionTombstone(
            workspaceID: tombstone.workspaceID,
            fileURL: tombstone.fileURL,
            operation: DomainRecordedOperation(
                fingerprint: operation.fingerprint,
                recordedAt: operation.recordedAt,
                outcome: outcome
            ),
            deletedAt: tombstone.deletedAt
        )
    }

    private func finalizeDeletedWorkspaceArtifacts(_ document: DomainWorkspaceDocument) -> [String] {
        let fileURL = document.fileURL.standardizedFileURL
        guard fileURL.lastPathComponent == "workspace.json" else { return [] }
        let workspaceDirectory = fileURL.deletingLastPathComponent()
        if document.metadata.customStoragePath != nil {
            return removeDeletedArtifact(
                at: workspaceDirectory.appendingPathComponent("_git_data", isDirectory: true),
                label: "workspace git-data directory"
            ).map { [$0] } ?? []
        }

        let expectedParent = workspaceRoot.standardizedFileURL
        let identitySuffix = "-\(document.workspaceID.uuidString)"
        guard workspaceDirectory.deletingLastPathComponent().standardizedFileURL == expectedParent,
              workspaceDirectory.lastPathComponent.hasSuffix(identitySuffix)
        else { return [] }
        return removeDeletedArtifact(
            at: workspaceDirectory,
            label: "workspace artifact directory"
        ).map { [$0] } ?? []
    }

    private func removeDeletedArtifact(at url: URL, label: String) -> String? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        do {
            try fileManager.removeItem(at: url)
            return nil
        } catch {
            return "\(label): \(error.localizedDescription)"
        }
    }

    private func externalDocumentBlocking(
        for snapshot: DomainWorkspaceSnapshot,
        savedDigest: String,
        knownMetadata: DomainFileMetadata
    ) -> DomainExternalDocumentProbe {
        let observedMetadata = fileMetadata(at: snapshot.document.fileURL)
        guard observedMetadata != knownMetadata else {
            return .unchanged(observedMetadata)
        }
        guard observedMetadata.exists else {
            return .missing(observedMetadata)
        }
        do {
            let bytes = try Data(contentsOf: snapshot.document.fileURL)
            let digest = DomainContentDigest.sha256(bytes)
            guard digest != savedDigest else { return .unchanged(observedMetadata) }
            let document = try DomainWorkspaceDocument.decode(
                documentBytes: bytes,
                fileURL: snapshot.document.fileURL
            )
            guard document.workspaceID == snapshot.document.workspaceID else {
                return .invalid(observedMetadata)
            }
            return .changed(document, observedMetadata)
        } catch {
            return .invalid(observedMetadata)
        }
    }

    private func fileMetadata(at url: URL) -> DomainFileMetadata {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
            return .missing
        }
        let modificationDate = attributes[.modificationDate] as? Date ?? .distantPast
        let modificationNanoseconds = Int64(
            (modificationDate.timeIntervalSince1970 * 1_000_000_000).rounded()
        )
        return DomainFileMetadata(
            exists: true,
            byteCount: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
            modificationNanoseconds: modificationNanoseconds,
            fileSystemNumber: (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0,
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        )
    }

    private func resolvedPendingSave(
        _ journal: DomainWorkingJournal,
        expectedWorkspaceID: UUID,
        savedBytes: @autoclosure () -> Data?
    ) -> (journal: DomainWorkingJournal, document: DomainWorkspaceDocument)? {
        guard journal.workspaceID == expectedWorkspaceID,
              let pendingSave = journal.pendingSave,
              let savedBytes = savedBytes(),
              DomainContentDigest.sha256(savedBytes) == pendingSave.documentDigest,
              let document = decodeWorkspaceDocument(
                  savedBytes,
                  fileURL: journal.fileURL,
                  expectedWorkspaceID: expectedWorkspaceID
              )
        else { return nil }
        let cleanRevisions = DomainRevisionState(
            workingRevision: journal.revisions.workingRevision,
            savedRevision: journal.revisions.workingRevision,
            dirtyRevision: nil
        )
        return (DomainWorkingJournal(
            workspaceID: journal.workspaceID,
            fileURL: journal.fileURL,
            revisions: cleanRevisions,
            savedDigest: pendingSave.documentDigest,
            workingDocument: nil,
            contextRevisions: journal.contextRevisions.mapValues { state in
                DomainRevisionState(
                    workingRevision: state.workingRevision,
                    savedRevision: state.workingRevision,
                    dirtyRevision: nil
                )
            },
            contextDigests: journal.contextDigests,
            contextTombstones: journal.contextTombstones,
            operations: journal.operations,
            updatedAt: journal.updatedAt
        ), document)
    }

    private func readJournal(workspaceID: UUID) -> Result<Data?, Error> {
        Result {
            let url = journalURL(workspaceID)
            try requireProfileOwnedFile(url)
            guard fileManager.fileExists(atPath: url.path) else { return nil }
            return try Data(contentsOf: url)
        }
    }

    private func decodeJournal(_ bytes: Result<Data?, Error>) -> Result<DomainWorkingJournal?, Error> {
        Result {
            try bytes.get().map { try decoder.decode(DomainWorkingJournal.self, from: $0) }
        }
    }

    private func loadJournal(workspaceID: UUID) -> Result<DomainWorkingJournal?, Error> {
        decodeJournal(readJournal(workspaceID: workspaceID))
    }

    private func loadSavedRevision(workspaceID: UUID, digest: String) throws -> DomainRevisionState {
        let url = revisionURL(workspaceID)
        try requireProfileOwnedFile(url)
        guard let data = try? Data(contentsOf: url),
              let record = try? decoder.decode(DomainSavedRevisionRecord.self, from: data),
              record.version <= DomainSavedRevisionRecord.schemaVersion,
              record.documentDigest == digest
        else { return .initial }
        return DomainRevisionState(
            workingRevision: record.savedRevision,
            savedRevision: record.savedRevision,
            dirtyRevision: nil
        )
    }

    private func readCurrentJournalOrSeed(document: DomainWorkspaceDocument) throws -> DomainWorkingJournal {
        // Every mutation of an existing workspace reads its durable state here before writing, so
        // a revision record outside the profile is refused before any commit.
        try requireProfileOwnedFile(revisionURL(document.workspaceID))
        switch loadJournal(workspaceID: document.workspaceID) {
        case let .success(journal?):
            try requireWorkspaceStorageBoundary([journal.fileURL])
            guard journal.version <= DomainWorkingJournal.schemaVersion else {
                throw DomainPersistenceError.futureJournal(journal.version)
            }
            guard journal.workspaceID == document.workspaceID,
                  journal.fileURL.standardizedFileURL == document.fileURL.standardizedFileURL
            else {
                throw DomainPersistenceError.invalidWorkspaceDocument(reason: "journal_identity_mismatch")
            }
            return resolvedPendingSave(
                journal,
                expectedWorkspaceID: document.workspaceID,
                savedBytes: try? Data(contentsOf: journal.fileURL)
            )?.journal ?? journal
        case .success(nil):
            let savedBytes = (try? Data(contentsOf: document.fileURL)) ?? document.documentBytes
            let savedDigest = DomainContentDigest.sha256(savedBytes)
            let revisions = try loadSavedRevision(workspaceID: document.workspaceID, digest: savedDigest)
            return DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: revisions,
                savedDigest: savedDigest,
                workingDocument: nil,
                contextRevisions: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                    ($0.identity.contextID, revisions)
                }),
                contextDigests: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                    ($0.identity.contextID, $0.contentDigest)
                }),
                contextTombstones: [:],
                operations: [],
                updatedAt: identity.createdAt
            )
        case let .failure(error):
            if Self.isWorkspaceStorageBoundaryViolation(error) { throw error }
            throw DomainPersistenceError.corruptJournal
        }
    }

    private func withExistingWorkspaceLocks<T>(
        document: DomainWorkspaceDocument,
        now: Date,
        _ body: (UInt64) throws -> T
    ) throws -> T {
        try withLock(at: lockDirectory.appendingPathComponent("workspace-catalog.lock")) {
            let catalog = try loadCurrentCatalog(now: now)
            let isDeleted = (catalog.deletions ?? []).contains {
                $0.workspaceID == document.workspaceID
            }
            guard !isDeleted else {
                throw DomainPersistenceError.stateConflict(
                    expected: catalog.revision,
                    actual: catalog.revision &+ 1
                )
            }
            return try withLock(at: lockURL(document.workspaceID)) {
                if let entry = catalog.entries.first(where: {
                    $0.workspaceID == document.workspaceID
                }) {
                    guard entry.fileURL.standardizedFileURL == document.fileURL.standardizedFileURL else {
                        throw DomainPersistenceError.stateConflict(
                            expected: catalog.revision,
                            actual: catalog.revision &+ 1
                        )
                    }
                    return try body(catalog.revision)
                }

                // A process may die after the create intent/document commit but before catalog
                // publication. Only that runtime-owned create marker may complete identity here;
                // an ordinary stale writer can never recreate a deleted/missing catalog entry.
                let recovered = try readCurrentJournalOrSeed(document: document)
                guard recovered.fileURL.standardizedFileURL == document.fileURL.standardizedFileURL,
                      recovered.operations.contains(where: { $0.before == nil })
                else {
                    throw DomainPersistenceError.stateConflict(
                        expected: catalog.revision,
                        actual: catalog.revision &+ 1
                    )
                }
                var entries = catalog.entries
                entries.append(.init(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL
                ))
                let repairedCatalog = RuntimeWorkspaceCatalog(
                    version: RuntimeWorkspaceCatalog.schemaVersion,
                    revision: catalog.revision &+ 1,
                    entries: entries.sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString },
                    deletions: catalog.deletions ?? [],
                    updatedAt: now
                )
                try DomainPersistenceLock.atomicWrite(
                    encoder.encode(repairedCatalog),
                    to: catalogURL
                )
                return try body(repairedCatalog.revision)
            }
        }
    }

    private func loadCurrentCatalog(now: Date) throws -> RuntimeWorkspaceCatalog {
        if fileManager.fileExists(atPath: catalogURL.path) {
            let current = try decoder.decode(
                RuntimeWorkspaceCatalog.self,
                from: Data(contentsOf: catalogURL)
            )
            guard current.version <= RuntimeWorkspaceCatalog.schemaVersion else {
                throw DomainPersistenceError.futureJournal(current.version)
            }
            try validateUniqueCatalogEntries(current.entries)
            try requireWorkspaceStorageBoundary(current.entries.map(\.fileURL))
            return current
        }
        let entries = try legacyCatalogEntries()
        try validateUniqueCatalogEntries(entries)
        try requireWorkspaceStorageBoundary(entries.map(\.fileURL))
        return RuntimeWorkspaceCatalog(
            version: RuntimeWorkspaceCatalog.schemaVersion,
            revision: 0,
            entries: entries,
            updatedAt: now
        )
    }

    private func validateUniqueCatalogEntries(_ entries: [RuntimeWorkspaceCatalog.Entry]) throws {
        guard Set(entries.map(\.workspaceID)).count == entries.count else {
            throw DomainPersistenceError.invalidWorkspaceDocument(reason: "duplicate_catalog_workspace_id")
        }
    }

    private func ensureLazyMigration(now: Date) throws {
        guard !fileManager.fileExists(atPath: policyURL.path) else { return }
        try withLock(at: lockDirectory.appendingPathComponent("runtime-policy.lock")) {
            guard !fileManager.fileExists(atPath: policyURL.path) else { return }
            // The rollback snapshot below reads every indexed document; refuse before any read or
            // write when one lies outside the workspace storage boundary.
            if configuration.enforcesWorkspaceStorageBoundary {
                try requireWorkspaceStorageBoundary(((try? legacyCatalogEntries()) ?? []).map(\.fileURL))
            }
            let rollbackName = "migration-\(Int(now.timeIntervalSince1970))-\(identity.runtimeID.uuidString)"
            let rollbackDirectory = rollbackRoot.appendingPathComponent(rollbackName, isDirectory: true)
            var artifacts: [RollbackManifest.Artifact] = []
            if let indexBytes = try? Data(contentsOf: indexURL) {
                let destination = rollbackDirectory.appendingPathComponent("workspacesIndex.json")
                try DomainPersistenceLock.atomicWrite(indexBytes, to: destination)
                artifacts.append(.init(relativePath: "workspacesIndex.json", digest: DomainContentDigest.sha256(indexBytes)))
            }
            for entry in (try? decoder.decode([LegacyWorkspaceIndexEntry].self, from: Data(contentsOf: indexURL))) ?? [] {
                let url = entry.customStoragePath?.appendingPathComponent("workspace.json")
                    ?? workspaceRoot
                    .appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id),
                        isDirectory: true
                    )
                    .appendingPathComponent("workspace.json")
                guard let bytes = try? Data(contentsOf: url) else { continue }
                let relative = "workspaces/\(entry.id.uuidString).json"
                try DomainPersistenceLock.atomicWrite(bytes, to: rollbackDirectory.appendingPathComponent(relative))
                artifacts.append(.init(relativePath: relative, digest: DomainContentDigest.sha256(bytes)))
            }
            if !fileManager.fileExists(atPath: catalogURL.path) {
                let catalog = try RuntimeWorkspaceCatalog(
                    version: RuntimeWorkspaceCatalog.schemaVersion,
                    revision: 0,
                    entries: legacyCatalogEntries(),
                    updatedAt: now
                )
                try DomainPersistenceLock.atomicWrite(encoder.encode(catalog), to: catalogURL)
            }
            if !configuration.legacyRuntimeDefaults.isEmpty {
                let defaultsURL = rollbackDirectory.appendingPathComponent("legacy-runtime-defaults.json")
                let defaultsBytes = try encoder.encode(configuration.legacyRuntimeDefaults)
                try DomainPersistenceLock.atomicWrite(defaultsBytes, to: defaultsURL)
                artifacts.append(.init(
                    relativePath: "legacy-runtime-defaults.json",
                    digest: DomainContentDigest.sha256(defaultsBytes)
                ))
            }
            let manifest = RollbackManifest(
                version: RollbackManifest.schemaVersion,
                profileIdentifier: configuration.profileIdentifier,
                runtimeID: identity.runtimeID,
                runtimeGeneration: identity.lifecycleGeneration,
                createdAt: now,
                artifacts: artifacts,
                legacyDefaultKeys: configuration.legacyRuntimeDefaults.keys.sorted()
            )
            try DomainPersistenceLock.atomicWrite(
                encoder.encode(manifest),
                to: rollbackDirectory.appendingPathComponent("manifest.json")
            )
            let policy = RuntimePolicyDocument(
                version: RuntimePolicyDocument.schemaVersion,
                profileIdentifier: configuration.profileIdentifier,
                legacyDefaultsPreserved: true,
                rollbackDirectoryName: rollbackName,
                migratedAt: now
            )
            try DomainPersistenceLock.atomicWrite(encoder.encode(policy), to: policyURL)
        }
    }

    private static let maximumRetainedOperationsPerWorkspace = 256

    private static func trimmedOperations(_ operations: [DomainRecordedOperation], now: Date) -> [DomainRecordedOperation] {
        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        return Array(
            operations.lazy
                .filter { $0.recordedAt >= cutoff }
                .suffix(maximumRetainedOperationsPerWorkspace)
        )
    }
}

private enum DomainPersistenceLock {
    private static let waitTimeoutNanoseconds: UInt64 = 2_000_000_000
    private static let retryDelayMicroseconds: useconds_t = 10000

    static func withLock<T>(
        at url: URL,
        cancellation: DomainBlockingCancellation?,
        _ body: () throws -> T
    ) throws -> T {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw DomainPersistenceError.writeFailed("lock_open_failed_\(errno)")
        }
        defer { close(descriptor) }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ waitTimeoutNanoseconds
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EAGAIN else {
                throw DomainPersistenceError.writeFailed("lock_acquire_failed_\(errno)")
            }
            try cancellation?.check()
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                throw DomainPersistenceError.lockTimedOut
            }
            usleep(retryDelayMicroseconds)
        }
        defer { flock(descriptor, LOCK_UN) }
        try cancellation?.check()
        return try body()
    }

    static func atomicWrite(_ data: Data, to destination: URL, replacesFile: Bool = true) throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw DomainPersistenceError.writeFailed("temp_open_failed_\(errno)")
        }
        var descriptorIsOpen = true
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let count = Darwin.write(
                        descriptor,
                        baseAddress.advanced(by: written),
                        rawBuffer.count - written
                    )
                    guard count > 0 else {
                        throw DomainPersistenceError.writeFailed("write_failed_\(errno)")
                    }
                    written += count
                }
            }
            guard fsync(descriptor) == 0 else {
                throw DomainPersistenceError.writeFailed("fsync_failed_\(errno)")
            }
            close(descriptor)
            descriptorIsOpen = false
            // exFAT and FAT can't refuse to replace a file, so this looks once more there.
            guard renamex_np(temporary.path, destination.path, replacesFile ? 0 : UInt32(RENAME_EXCL)) == 0
                || errno == ENOTSUP && access(destination.path, F_OK) != 0 && rename(temporary.path, destination.path) == 0 else {
                throw DomainPersistenceError.writeFailed("rename_failed_\(errno)")
            }
            let directoryDescriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
            if directoryDescriptor >= 0 {
                _ = fsync(directoryDescriptor)
                close(directoryDescriptor)
            }
        } catch {
            if descriptorIsOpen {
                close(descriptor)
            }
            unlink(temporary.path)
            throw error
        }
    }
}
