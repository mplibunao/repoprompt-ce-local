import Darwin
import Foundation

protocol GlobalSettingsFileStoring {
    var fileURL: URL { get }
    var blockReason: GlobalSettingsPersistenceBlockReason? { get }

    func load() throws -> GlobalSettingsDocument
    func loadOrCreateDefault() -> (document: GlobalSettingsDocument, origin: SettingsOrigin)
    func readSnapshot() throws -> GlobalSettingsDocument
    var canReset: Bool { get }
    func save(_ document: GlobalSettingsDocument) throws
    func saveStartupMigrationPreservingUnknownFields(
        _ document: GlobalSettingsDocument,
        includeModelSelectionRepair: Bool
    ) throws
    /// User-initiated recovery: backs up the offending file, writes a current-schema replacement, clears the block.
    @discardableResult
    func performUserInitiatedRecovery(replacementDocument: GlobalSettingsDocument) -> Bool
    /// User-initiated compatible import: backs up a foreign/incompatible file, imports CE-known
    /// fields, writes a current-schema document, and clears the block.
    @discardableResult
    func performUserInitiatedCompatibleImport() -> Bool
}

enum SettingsOrigin {
    case existing, missing, fallback
}

enum GlobalSettingsPersistenceBlockReason: Equatable {
    case writerBusy, changedOnDisk, missingOnDisk, loadFailed

    /// On-disk schema is newer than this build supports (`onDiskVersion` > `supportedVersion`).
    case unsupportedFutureSchema(onDiskVersion: Int, supportedVersion: Int)
    /// On-disk settings are JSON, but belong to a different or unrecognized settings schema lineage.
    case incompatibleSchema
    /// The on-disk file is unreadable and could not be copied to the Backups folder.
    case corruptUnrecoverable
    /// The settings file could not be written, for example due to permissions or disk space.
    case saveFailed
    /// A same-lineage false-v4 file could not be safely verified, backed up, or atomically normalized.
    case automaticSchemaNormalizationFailed
}

/// File-backed store for the versioned global settings document.
///
/// Primary location:
/// `~/Library/Application Support/RepoPrompt CE/Settings/globalSettings.json`
///
/// Schema identity is `(schemaLineage, schemaVersion)`, not `schemaVersion` alone.
/// See `docs/architecture/settings-persistence.md` before changing the preservation rules.
final class GlobalSettingsFileStore: GlobalSettingsFileStoring {
    static let settingsDirectoryName = "Settings"
    static let filename = "globalSettings.json"

    let fileURL: URL
    private let fileManager: FileManager
    private let now: () -> Date
    private let startupLockWait: Duration
    private let backupWriter: (Data, URL) throws -> Void
    private let atomicWriter: (Data, URL) throws -> Void

    private enum Observation: Equatable {
        case unobserved, absent, file(Data)
    }

    private var observation = Observation.unobserved
    private(set) var blockReason: GlobalSettingsPersistenceBlockReason?

    init(
        fileURL: URL = GlobalSettingsFileStore.defaultFileURL(),
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init,
        startupLockWait: Duration = .seconds(2),
        backupWriter: @escaping (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        },
        atomicWriter: @escaping (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        }
    ) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        self.now = now
        self.startupLockWait = startupLockWait
        self.backupWriter = backupWriter
        self.atomicWriter = atomicWriter
    }

    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        settingsDirectoryURL(fileManager: fileManager)
            .appendingPathComponent(filename)
    }

    static func settingsDirectoryURL(fileManager: FileManager = .default) -> URL {
        MCPFilesystemConstants.identity.applicationSupportRootURL(fileManager: fileManager)
            .appendingPathComponent(settingsDirectoryName, isDirectory: true)
    }

    func load() throws -> GlobalSettingsDocument {
        blockReason = .loadFailed
        return try withLock { try decode(Data(contentsOf: fileURL)) }
    }

    func readSnapshot() throws -> GlobalSettingsDocument {
        let snapshot = GlobalSettingsFileStore(fileURL: fileURL)
        return try snapshot.decode(Data(contentsOf: fileURL), normalize: false)
    }

    private func decode(_ data: Data, normalize: Bool = true) throws -> GlobalSettingsDocument {
        observation = .file(data)
        let header: GlobalSettingsDocumentHeader
        do {
            header = try Self.decoder.decode(GlobalSettingsDocumentHeader.self, from: data)
        } catch {
            if Self.isJSONDocument(data) {
                blockReason = .incompatibleSchema
                throw GlobalSettingsFileStoreError.incompatibleSchema
            }
            throw error
        }
        if let reason = Self.preservationBlockReason(for: header) {
            blockReason = reason
            if case let .unsupportedFutureSchema(version, _) = reason {
                throw GlobalSettingsFileStoreError.unsupportedFutureSchema(version)
            }
            throw GlobalSettingsFileStoreError.incompatibleSchema
        }
        if let detail = Self.unportedContentPreservationDetail(data: data) {
            // Same-lineage documents whose content this build cannot fully represent (malformed
            // Oracle rosters, parameter pins for providers/kinds absent here) are preserved with
            // the incompatible-schema banner: a typed re-encode would silently discard them.
            blockReason = .incompatibleSchema
            print("⚠️ Global settings JSON contains content this build cannot represent (\(detail)); preserving file and using in-memory defaults for this launch.")
            throw GlobalSettingsFileStoreError.incompatibleSchema
        }
        let document: GlobalSettingsDocument
        do {
            document = try Self.decoder.decode(GlobalSettingsDocument.self, from: data)
        } catch {
            if Self.shouldPreserveFailedFalseV4Decode(data: data, header: header) {
                blockReason = .automaticSchemaNormalizationFailed
                throw GlobalSettingsFileStoreError.automaticSchemaNormalizationFailed
            }
            throw error
        }

        if Self.hasInvalidPresentAgentModelsField(data: data, header: header) {
            blockReason = .automaticSchemaNormalizationFailed
            throw GlobalSettingsFileStoreError.automaticSchemaNormalizationFailed
        }

        if Self.shouldNormalizeFalseV4Document(data: data, header: header, document: document) {
            blockReason = .automaticSchemaNormalizationFailed
            guard normalize else { return document }
            do {
                try normalizeFalseV4Document(data)
                var normalizedDocument = document
                normalizedDocument.schemaVersion = GlobalSettingsDocument.baselineSchemaVersion
                return normalizedDocument
            } catch {
                throw GlobalSettingsFileStoreError.automaticSchemaNormalizationFailed
            }
        }

        blockReason = nil
        return document
    }

    func loadOrCreateDefault() -> (document: GlobalSettingsDocument, origin: SettingsOrigin) {
        let fallback = defaultDocument()
        guard blockReason == nil else {
            // Returning defaults must not carry over permission to retry the previous save.
            if canSave {
                blockReason = .loadFailed
            }
            return (fallback, .fallback)
        }
        blockReason = .loadFailed
        do {
            return try withLock(waitingUntil: .now + startupLockWait) {
                guard let data = try readData() else {
                    guard observation == .unobserved else { return (fallback, .fallback) }
                    observation = .absent
                    blockReason = .saveFailed
                    try replace(encode(fallback))
                    return (fallback, .missing)
                }
                do {
                    return try (decode(data), .existing)
                } catch is DecodingError {
                    blockReason = .corruptUnrecoverable
                    try backup(data, label: "corrupt")
                    blockReason = .loadFailed
                    try replace(encode(fallback))
                    return (fallback, .fallback)
                }
            }
        } catch GlobalSettingsFileStoreError.writerBusy {
            // Atomic replacement lets us read a complete document. Decode records its bytes for the next save.
            guard let document = try? decode(Data(contentsOf: fileURL), normalize: false) else {
                return (fallback, .fallback)
            }
            return (document, .existing)
        } catch {
            return (fallback, observation == .absent && blockReason == .saveFailed ? .missing : .fallback)
        }
    }

    var canReset: Bool {
        switch blockReason {
        case .unsupportedFutureSchema, .incompatibleSchema, .corruptUnrecoverable, .automaticSchemaNormalizationFailed: true
        case .saveFailed: observation != .absent
        default: false
        }
    }

    func performUserInitiatedCompatibleImport() -> Bool {
        recover(label: "imported") { data in
            guard blockReason == .incompatibleSchema else { return nil }
            let header = try Self.decoder.decode(GlobalSettingsDocumentHeader.self, from: data)
            let sameLineageRejectedExperimental = (
                header.schemaLineage?.trimmingCharacters(in: .whitespacesAndNewlines)
                    == GlobalSettingsDocument.schemaLineage
            )
                && GlobalSettingsDocument.rejectedExperimentalSchemaVersions.contains(header.schemaVersion)
            guard !sameLineageRejectedExperimental else { return nil }
            return try importedSettings(from: data)
        }
    }

    private func importedSettings(from data: Data) throws -> GlobalSettingsDocument {
        let importedDocument = try Self.decoder.decode(GlobalSettingsDocument.self, from: data)
        return GlobalSettingsDocument(
            updatedAt: importedDocument.updatedAt,
            copySettings: importedDocument.copySettings,
            chatSettings: importedDocument.chatSettings,
            agentModelsSettings: importedDocument.agentModelsSettings,
            globalDefaults: importedDocument.globalDefaults,
            scalarPreferences: importedDocument.scalarPreferences
        )
    }

    func performUserInitiatedRecovery(replacementDocument: GlobalSettingsDocument) -> Bool {
        recover(label: "superseded") { _ in replacementDocument }
    }

    private func recover(label: String, replacement: (Data) throws -> GlobalSettingsDocument?) -> Bool {
        guard observation != .unobserved else { return false }
        do {
            return try withLock {
                guard let data = try checkedInput(), canReset, let document = try replacement(data) else { return false }
                try backup(data, label: label)
                try replace(encode(document))
                return true
            }
        } catch {
            print("⚠️ Failed to recover global settings: \(error)")
            return false
        }
    }

    func save(_ document: GlobalSettingsDocument) throws {
        try write(document, migrationRepair: nil)
    }

    private func encode(_ document: GlobalSettingsDocument) throws -> Data {
        var documentToWrite = document
        documentToWrite.schemaVersion = documentToWrite.requiredSchemaVersion
        documentToWrite.schemaLineage = GlobalSettingsDocument.schemaLineage
        documentToWrite.updatedAt = now()
        return try Self.encoder.encode(documentToWrite)
    }

    func saveStartupMigrationPreservingUnknownFields(
        _ document: GlobalSettingsDocument,
        includeModelSelectionRepair: Bool
    ) throws {
        try write(document, migrationRepair: includeModelSelectionRepair)
    }

    private func write(_ document: GlobalSettingsDocument, migrationRepair: Bool?) throws {
        do {
            try withLock {
                let input = try checkedInput()
                guard canSave else { throw GlobalSettingsFileStoreError.reloadRequired }
                let data = try encode(document)
                if let migrationRepair, let input {
                    try replace(migratedData(input, knownData: data, includeModelSelectionRepair: migrationRepair))
                } else {
                    try replace(data)
                }
            }
        } catch {
            if canSave {
                let busy = error as? GlobalSettingsFileStoreError == .writerBusy
                blockReason = migrationRepair != nil || observation == .unobserved ? .loadFailed : (busy ? .writerBusy : .saveFailed)
            }
            throw error
        }
    }

    private func migratedData(_ input: Data, knownData: Data, includeModelSelectionRepair: Bool) throws -> Data {
        guard let knownRoot = try JSONSerialization.jsonObject(with: knownData) as? [String: Any],
              var rawRoot = try JSONSerialization.jsonObject(with: input) as? [String: Any],
              let knownScalarPreferences = knownRoot["scalarPreferences"] as? [String: Any],
              let knownContextBuilder = knownScalarPreferences["contextBuilder"],
              let knownFileSystem = knownScalarPreferences["fileSystem"] as? [String: Any],
              let knownGlobalIgnoreDefaults = knownFileSystem["globalIgnoreDefaults"],
              let knownGlobalDefaults = knownRoot["globalDefaults"] as? [String: Any]
        else {
            throw GlobalSettingsFileStoreError.contextBuilderMigrationEncodingFailed
        }

        var rawScalarPreferences = rawRoot["scalarPreferences"] as? [String: Any] ?? [:]
        if rawScalarPreferences["contextBuilder"] == nil || rawScalarPreferences["contextBuilder"] is NSNull {
            rawScalarPreferences["contextBuilder"] = knownContextBuilder
        }
        var rawFileSystem = rawScalarPreferences["fileSystem"] as? [String: Any] ?? [:]
        rawFileSystem["globalIgnoreDefaults"] = knownGlobalIgnoreDefaults
        rawScalarPreferences["fileSystem"] = rawFileSystem
        if includeModelSelectionRepair,
           let knownModelSelection = knownScalarPreferences["modelSelection"] as? [String: Any]
        {
            var rawModelSelection = rawScalarPreferences["modelSelection"] as? [String: Any] ?? [:]
            if let value = knownModelSelection["syncChatModelWithOracle"] {
                rawModelSelection["syncChatModelWithOracle"] = value
            } else {
                rawModelSelection.removeValue(forKey: "syncChatModelWithOracle")
            }
            rawScalarPreferences["modelSelection"] = rawModelSelection
        }
        rawRoot["scalarPreferences"] = rawScalarPreferences

        let knownAgentModels = knownRoot["agentModelsSettingsByWorkspaceID"] as? [String: Any] ?? [:]
        let rawAgentModels = rawRoot["agentModelsSettingsByWorkspaceID"] as? [String: Any] ?? [:]
        var rawAgentModelsByCanonicalID: [String: Any] = [:]
        for rawWorkspaceID in rawAgentModels.keys.sorted() {
            guard let workspaceID = UUID(uuidString: rawWorkspaceID),
                  let rawValue = rawAgentModels[rawWorkspaceID]
            else {
                continue
            }
            let canonicalID = workspaceID.uuidString
            // Canonical spelling wins duplicates; otherwise the lexicographically first key wins
            if rawAgentModelsByCanonicalID[canonicalID] == nil || rawWorkspaceID == canonicalID {
                rawAgentModelsByCanonicalID[canonicalID] = rawValue
            }
        }

        var migratedAgentModels: [String: Any] = [:]
        for (workspaceID, knownValue) in knownAgentModels {
            guard let knownWorkspace = knownValue as? [String: Any] else {
                migratedAgentModels[workspaceID] = knownValue
                continue
            }
            var rawWorkspace = rawAgentModelsByCanonicalID[workspaceID] as? [String: Any] ?? knownWorkspace
            if includeModelSelectionRepair,
               let knownProfile = knownWorkspace["profile"] as? [String: Any]
            {
                var rawProfile = rawWorkspace["profile"] as? [String: Any] ?? knownProfile
                if let value = knownProfile["syncChatModelWithOracle"] {
                    rawProfile["syncChatModelWithOracle"] = value
                } else {
                    rawProfile.removeValue(forKey: "syncChatModelWithOracle")
                }
                rawWorkspace["profile"] = rawProfile
            }
            migratedAgentModels[workspaceID] = rawWorkspace
        }
        if migratedAgentModels.isEmpty {
            rawRoot.removeValue(forKey: "agentModelsSettingsByWorkspaceID")
        } else {
            rawRoot["agentModelsSettingsByWorkspaceID"] = migratedAgentModels
        }

        var rawGlobalDefaults = rawRoot["globalDefaults"] as? [String: Any] ?? [:]
        for key in [
            "discoverAgentRaw",
            "discoverModelsByAgent",
            "didUserSetDiscoverAgentDefaults",
            "contextBuilderAgentRaw"
        ] {
            if let value = knownGlobalDefaults[key] {
                rawGlobalDefaults[key] = value
            } else {
                rawGlobalDefaults.removeValue(forKey: key)
            }
        }
        rawRoot["globalDefaults"] = rawGlobalDefaults

        let legacyWorkspaceKeys = [
            "lastUsedDiscoverAgentRaw",
            "lastUsedDiscoverModelsByAgent",
            "discoveryTokenBudget",
            "discoveryEnhancementMode",
            "discoveryAutoGeneratePlan",
            "discoveryAllowClarifyingQuestions",
            "discoveryAllowClarifyingQuestionsForMCP",
            "discoveryQuestionTimeoutSeconds",
            "discoveryPlanTokenBudget",
            "contextBuilderAgentRaw",
            "contextBuilderAgentModelRaw",
            "didUserSetDiscoverAgentDefaults",
            "didUserSetContextBuilderDefaults",
            "didAutoApplyRecommendationsAt"
        ]
        if var rawChatSettings = rawRoot["chatSettingsByWorkspaceID"] as? [String: Any] {
            for (workspaceID, value) in rawChatSettings {
                guard var workspaceSettings = value as? [String: Any] else { continue }
                for key in legacyWorkspaceKeys {
                    workspaceSettings.removeValue(forKey: key)
                }
                rawChatSettings[workspaceID] = workspaceSettings
            }
            rawRoot["chatSettingsByWorkspaceID"] = rawChatSettings
        }

        rawRoot["schemaVersion"] = knownRoot["schemaVersion"]
        rawRoot["schemaLineage"] = knownRoot["schemaLineage"]
        rawRoot["updatedAt"] = knownRoot["updatedAt"]
        return try JSONSerialization.data(withJSONObject: rawRoot, options: [.prettyPrinted, .sortedKeys])
    }

    private var canSave: Bool {
        blockReason == nil || (observation != .unobserved && (blockReason == .writerBusy || blockReason == .saveFailed))
    }

    private func readData() throws -> Data? {
        do {
            return try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            blockReason = .loadFailed
            throw error
        }
    }

    private func checkedInput() throws -> Data? {
        if observation == .unobserved {
            guard canSave else { throw GlobalSettingsFileStoreError.reloadRequired }
            observation = .absent
        }
        let data = try readData()
        guard observation == (data.map(Observation.file) ?? .absent) else {
            blockReason = data == nil ? .missingOnDisk : .changedOnDisk
            throw GlobalSettingsFileStoreError.reloadRequired
        }
        return data
    }

    private func replace(_ data: Data) throws {
        _ = try checkedInput()
        try atomicWriter(data, fileURL)
        observation = .file(data)
        blockReason = nil
    }

    private func defaultDocument() -> GlobalSettingsDocument {
        GlobalSettingsDocument(
            schemaVersion: GlobalSettingsDocument.baselineSchemaVersion,
            updatedAt: now(),
            globalDefaults: GlobalDefaults(discoverAgentRaw: nil, discoverModelsByAgent: nil),
            scalarPreferences: GlobalScalarPreferences()
        )
    }

    /// Lock a stable sibling because atomic replacement changes the identity of the JSON file.
    private func withLock<T>(waitingUntil deadline: ContinuousClock.Instant? = nil, _ operation: () throws -> T) throws -> T {
        try ensureSettingsDirectoryExists()
        let descriptor = Darwin.open(fileURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(descriptor) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EAGAIN else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard let deadline, ContinuousClock.now < deadline else {
                throw GlobalSettingsFileStoreError.writerBusy
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private func ensureSettingsDirectoryExists() throws {
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    private enum RawAgentModelsFieldState: Equatable {
        case absent
        case emptyObject
        case nonemptyObject
        case invalidPresent
    }

    private static func falseV4RawAgentModelsFieldState(
        data: Data,
        header: GlobalSettingsDocumentHeader
    ) -> RawAgentModelsFieldState? {
        guard header.schemaVersion == GlobalSettingsDocument.workspaceAgentModelsSchemaVersion,
              header.schemaLineage?.trimmingCharacters(in: .whitespacesAndNewlines) == GlobalSettingsDocument.schemaLineage,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        guard let rawAgentModels = root["agentModelsSettingsByWorkspaceID"] else {
            return .absent
        }
        guard let object = rawAgentModels as? [String: Any] else {
            return .invalidPresent
        }
        return object.isEmpty ? .emptyObject : .nonemptyObject
    }

    private static func shouldPreserveFailedFalseV4Decode(
        data: Data,
        header: GlobalSettingsDocumentHeader
    ) -> Bool {
        guard let state = falseV4RawAgentModelsFieldState(data: data, header: header) else {
            return false
        }
        return state != .nonemptyObject
    }

    private static func hasInvalidPresentAgentModelsField(
        data: Data,
        header: GlobalSettingsDocumentHeader
    ) -> Bool {
        falseV4RawAgentModelsFieldState(data: data, header: header) == .invalidPresent
    }

    private static func shouldNormalizeFalseV4Document(
        data: Data,
        header: GlobalSettingsDocumentHeader,
        document: GlobalSettingsDocument
    ) -> Bool {
        guard document.requiredSchemaVersion == GlobalSettingsDocument.baselineSchemaVersion else {
            return false
        }
        switch falseV4RawAgentModelsFieldState(data: data, header: header) {
        case .absent, .emptyObject:
            return true
        case .nonemptyObject, .invalidPresent, nil:
            return false
        }
    }

    private func normalizeFalseV4Document(_ originalData: Data) throws {
        guard var root = try JSONSerialization.jsonObject(with: originalData) as? [String: Any],
              root["schemaVersion"] as? Int == GlobalSettingsDocument.workspaceAgentModelsSchemaVersion,
              (root["schemaLineage"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
              == GlobalSettingsDocument.schemaLineage
        else {
            throw GlobalSettingsFileStoreError.automaticSchemaNormalizationFailed
        }
        if let rawAgentModels = root["agentModelsSettingsByWorkspaceID"],
           (rawAgentModels as? [String: Any])?.isEmpty != true
        {
            throw GlobalSettingsFileStoreError.automaticSchemaNormalizationFailed
        }

        try backup(originalData, label: "false-v4")

        root["schemaVersion"] = GlobalSettingsDocument.baselineSchemaVersion
        let normalizedData = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        )
        try replace(normalizedData)
    }

    private func backup(_ data: Data, label: String) throws {
        let backupDirectory = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("Backups", isDirectory: true)
        try fileManager.createDirectory(at: backupDirectory, withIntermediateDirectories: true)

        let stamp = Self.backupTimestamp(for: now())
        var backupURL = backupDirectory
            .appendingPathComponent("globalSettings.\(label)-\(stamp).json")
        if fileManager.fileExists(atPath: backupURL.path) {
            backupURL = backupDirectory
                .appendingPathComponent("globalSettings.\(label)-\(stamp)-\(UUID().uuidString).json")
        }
        try backupWriter(data, backupURL)
    }

    static func shouldPreserveWithoutLoading(
        schemaVersion: Int,
        schemaLineage: String?,
        supportedVersion: Int = GlobalSettingsDocument.currentSchemaVersion
    ) -> Bool {
        preservationBlockReason(
            schemaVersion: schemaVersion,
            schemaLineage: schemaLineage,
            supportedVersion: supportedVersion
        ) != nil
    }

    static func preservationBlockReason(
        schemaVersion: Int,
        schemaLineage: String?,
        supportedVersion: Int = GlobalSettingsDocument.currentSchemaVersion
    ) -> GlobalSettingsPersistenceBlockReason? {
        let normalizedLineage = schemaLineage?.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedLineage == GlobalSettingsDocument.schemaLineage {
            if GlobalSettingsDocument.rejectedExperimentalSchemaVersions.contains(schemaVersion) {
                return .incompatibleSchema
            }
            return schemaVersion > supportedVersion
                ? .unsupportedFutureSchema(onDiskVersion: schemaVersion, supportedVersion: supportedVersion)
                : nil
        }
        if normalizedLineage != nil {
            return .incompatibleSchema
        }

        // COMPATIBILITY INVARIANT — do not simplify this to `schemaVersion > supportedVersion`.
        // Numeric schema versions above the inherited v1/v2 CE baseline are ambiguous without a
        // lineage marker: classic/internal RepoPrompt wrote unlineaged v3/v4 globalSettings.json
        // into live Application Support folders before CE introduced `schemaLineage`. An
        // unlineaged version above the frozen ceiling is therefore foreign, permanently — even
        // after CE's own currentSchemaVersion catches up numerically. Guarded by
        // testLegacyUnlineagedCeilingIsFrozenAtTwo and
        // testUnlineagedHigherSchemaStaysBlockedAfterFutureNumericSchemaCatchup.
        // See docs/architecture/settings-persistence.md.
        return schemaVersion > GlobalSettingsDocument.legacyUnlineagedSchemaVersionCeiling ? .incompatibleSchema : nil
    }

    private static func preservationBlockReason(for header: GlobalSettingsDocumentHeader) -> GlobalSettingsPersistenceBlockReason? {
        preservationBlockReason(schemaVersion: header.schemaVersion, schemaLineage: header.schemaLineage)
    }

    // MARK: - Unrepresentable-content admission

    /// Scan before decoding. Saves compare the file with the bytes the store last loaded or wrote.
    /// A typed save must not silently discard an Oracle roster
    /// that isn't a list of strings, or parameter pins keyed by providers/kinds that do not exist
    /// here. Effort `valueRaw` strings are deliberately NOT checked — an unadvertised saved value
    /// is valid stored intent that the UI displays and a real run rejects honestly.
    ///
    /// Returns a human-readable block detail, or nil when the content is fully representable.
    /// Non-JSON input is not this scan's decision (the decode path owns that failure).
    static func unportedContentPreservationDetail(data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let detail = malformedOracleRosterDetail(root) {
            return detail
        }
        return unrepresentableParameterEnumDetail(root)
    }

    /// A roster that isn't a list of strings blocks: the typed decode reads it as no roster, so
    /// the next save would drop it. A missing value, null and any list of strings pass.
    private static func malformedOracleRosterDetail(_ root: [String: Any]) -> String? {
        if let scalarPreferences = root["scalarPreferences"] as? [String: Any],
           let modelSelection = scalarPreferences["modelSelection"] as? [String: Any],
           let detail = malformedRosterArrayDetail(
               modelSelection["additionalOracleModels"],
               fieldPath: "scalarPreferences.modelSelection.additionalOracleModels"
           )
        {
            return detail
        }
        if let agentModels = root["agentModelsSettingsByWorkspaceID"] as? [String: Any] {
            for workspaceID in agentModels.keys.sorted() {
                guard let workspace = agentModels[workspaceID] as? [String: Any],
                      let profile = workspace["profile"] as? [String: Any]
                else { continue }
                if let detail = malformedRosterArrayDetail(
                    profile["additionalOracleModelRaws"],
                    fieldPath: "agentModelsSettingsByWorkspaceID.\(workspaceID).profile.additionalOracleModelRaws"
                ) {
                    return detail
                }
            }
        }
        return nil
    }

    private static func malformedRosterArrayDetail(_ value: Any?, fieldPath: String) -> String? {
        switch value {
        case nil, is NSNull, is [String]:
            nil
        default:
            "malformed Oracle roster at \(fieldPath)"
        }
    }

    /// Parameter documents containing provider/kind enum raw values this build cannot
    /// represent block: coherence would silently drop those pin buckets on the next typed save,
    /// so the file is preserved for a build that can represent them instead. Scoped to the
    /// schema-v8 parameter structures only — legacy plain-string maps (models by agent, role
    /// overrides) predate parameters and keep their existing tolerance.
    private static func unrepresentableParameterEnumDetail(_ root: [String: Any]) -> String? {
        let globalDefaults = root["globalDefaults"] as? [String: Any] ?? [:]
        if let detail = unrepresentableParameterBucketDetail(
            roleModelParameters: globalDefaults["mcpAgentRoleModelParameters"],
            contextBuilderModelParameters: globalDefaults["contextBuilderModelParametersByAgent"],
            fieldPath: "globalDefaults"
        ) {
            return detail
        }
        if let agentModels = root["agentModelsSettingsByWorkspaceID"] as? [String: Any] {
            for workspaceID in agentModels.keys.sorted() {
                guard let workspace = agentModels[workspaceID] as? [String: Any],
                      let profile = workspace["profile"] as? [String: Any]
                else { continue }
                if let detail = unrepresentableParameterBucketDetail(
                    roleModelParameters: profile["mcpAgentRoleModelParameters"],
                    contextBuilderModelParameters: profile["contextBuilderModelParametersByAgent"],
                    fieldPath: "agentModelsSettingsByWorkspaceID.\(workspaceID).profile"
                ) {
                    return detail
                }
            }
        }
        return nil
    }

    private static func unrepresentableParameterBucketDetail(
        roleModelParameters: Any?,
        contextBuilderModelParameters: Any?,
        fieldPath: String
    ) -> String? {
        if let buckets = roleModelParameters as? [String: Any] {
            for roleRaw in buckets.keys.sorted() {
                guard AgentModelCatalog.TaskLabelKind(rawValue: roleRaw) != nil else {
                    return "unknown role raw value '\(roleRaw)' in mcpAgentRoleModelParameters at \(fieldPath)"
                }
                if let detail = unrepresentableSelectionDetail(
                    buckets[roleRaw],
                    fieldPath: "\(fieldPath).mcpAgentRoleModelParameters.\(roleRaw)"
                ) {
                    return detail
                }
            }
        } else if let nonNull = roleModelParameters, !(nonNull is NSNull) {
            return "unrecognized shape for mcpAgentRoleModelParameters at \(fieldPath)"
        }
        if let buckets = contextBuilderModelParameters as? [String: Any] {
            for agentRaw in buckets.keys.sorted() {
                guard AgentProviderKind(rawValue: agentRaw) != nil else {
                    return "unknown provider raw value '\(agentRaw)' in contextBuilderModelParametersByAgent at \(fieldPath)"
                }
                if let detail = unrepresentableSelectionDetail(
                    buckets[agentRaw],
                    fieldPath: "\(fieldPath).contextBuilderModelParametersByAgent.\(agentRaw)"
                ) {
                    return detail
                }
            }
        } else if let nonNull = contextBuilderModelParameters, !(nonNull is NSNull) {
            return "unrecognized shape for contextBuilderModelParametersByAgent at \(fieldPath)"
        }
        return nil
    }

    private static func unrepresentableSelectionDetail(_ value: Any?, fieldPath: String) -> String? {
        switch value {
        case nil, is NSNull:
            return nil
        case let selections as [Any]:
            for selection in selections {
                guard let object = selection as? [String: Any] else {
                    return "unrecognized parameter selection entry at \(fieldPath)"
                }
                guard let providerRaw = object["providerID"] as? String,
                      ACPProviderID(rawValue: providerRaw) != nil
                else {
                    return "unknown provider raw value in parameter selection at \(fieldPath)"
                }
                guard let kindRaw = object["kind"] as? String,
                      ACPModelParameterKind(rawValue: kindRaw) != nil
                else {
                    return "unknown parameter kind raw value in parameter selection at \(fieldPath)"
                }
            }
            return nil
        default:
            return "unrecognized shape for parameter selections at \(fieldPath)"
        }
    }

    private static func isJSONDocument(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data)) != nil
    }

    private static func backupTimestamp(for date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
            .replacingOccurrences(of: ":", with: "-")
    }

    private struct GlobalSettingsDocumentHeader: Decodable {
        let schemaVersion: Int
        let schemaLineage: String?
    }

    enum GlobalSettingsFileStoreError: Error, Equatable {
        case unsupportedFutureSchema(Int)
        case incompatibleSchema
        case writerBusy
        case reloadRequired
        case automaticSchemaNormalizationFailed
        case contextBuilderMigrationEncodingFailed
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
