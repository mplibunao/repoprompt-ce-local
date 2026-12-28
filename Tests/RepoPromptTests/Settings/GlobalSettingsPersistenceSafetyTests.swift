import Foundation
@testable import RepoPromptApp
import XCTest

/// Guards the durable behavior of the Agent Models pin buckets and saved Oracle rosters:
/// content-derived schema stamping, the rejected experimental v6, content preservation, bucket
/// coherence, and the frozen-codec rollback boundary.
@MainActor
final class GlobalSettingsPersistenceSafetyTests: XCTestCase {
    private var temporaryRoot: URL!

    override func setUpWithError() throws {
        temporaryRoot = try makeTemporaryRoot()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    // MARK: - Conflicting writes

    func testStaleStorePreservesNewerRostersUntilRelaunch() throws {
        let stale = try makeStore()
        let writer = try makeStore()
        let workspaceID = UUID()
        var profile = writer.globalAgentModelsProfile()
        profile.additionalOracleModelRaws = ["future/model", "x-ai/grok-code"]
        writer.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)
        writer.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        writer.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useGlobalSettings)
        let winner = try Data(contentsOf: fileURL)

        stale.setShowTooltips(false)
        XCTAssertFalse(stale.showTooltips())
        XCTAssertEqual(stale.persistenceBlockReason, .changedOnDisk)
        XCTAssertFalse(stale.retryBlockedPersistenceSave())
        stale.setFontScaleBodySize(18)
        XCTAssertEqual(try Data(contentsOf: fileURL), winner)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.deletingLastPathComponent().appendingPathComponent("Backups").path))

        let relaunched = try makeStore()
        relaunched.setShowTooltips(false)
        let saved = try makeStore()
        XCTAssertFalse(saved.showTooltips())
        XCTAssertEqual(saved.globalAgentModelsProfile().additionalOracleModelRaws, profile.additionalOracleModelRaws)
        XCTAssertEqual(saved.workspaceAgentModelsProfile(for: workspaceID)?.additionalOracleModelRaws, profile.additionalOracleModelRaws)
    }

    func testSecondStartupAfterBusySaveCannotOverwriteRosterWithDefaults() throws {
        let seed = try makeStore()
        var profile = seed.globalAgentModelsProfile()
        profile.additionalOracleModelRaws = ["x-ai/grok-code"]
        seed.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)
        let original = try Data(contentsOf: fileURL)

        let store = GlobalSettingsFileStore(fileURL: fileURL)
        let populated = store.loadOrCreateDefault().document
        XCTAssertEqual(populated.scalarPreferences?.modelSelection?.additionalOracleModels, profile.additionalOracleModelRaws)
        var fallback: GlobalSettingsDocument?
        let holder = GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { _, _ in
            XCTAssertThrowsError(try store.save(populated))
            XCTAssertEqual(store.blockReason, .writerBusy)
            fallback = store.loadOrCreateDefault().document
            throw CocoaError(.fileWriteNoPermission)
        })
        let document = try holder.load()
        XCTAssertThrowsError(try holder.save(document))

        let defaults = try XCTUnwrap(fallback)
        XCTAssertThrowsError(try store.save(defaults))
        XCTAssertEqual(store.blockReason, .loadFailed)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    func testOnlyBusyAndOrdinaryWriteFailuresAllowRetry() throws {
        for reason: GlobalSettingsPersistenceBlockReason in [.writerBusy, .saveFailed, .changedOnDisk, .missingOnDisk, .loadFailed] {
            try? FileManager.default.removeItem(at: fileURL)
            _ = try makeStore()
            let original = try Data(contentsOf: fileURL)
            var failWrite = reason == .saveFailed
            let store = try makeStore(fileStore: GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { data, url in
                if failWrite {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try data.write(to: url, options: .atomic)
            }))

            switch reason {
            case .writerBusy:
                let holder = GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { _, _ in
                    store.setShowTooltips(false)
                    throw CocoaError(.fileWriteNoPermission)
                })
                let document = try holder.load()
                XCTAssertThrowsError(try holder.save(document))
            case .changedOnDisk:
                try (original + Data("\n".utf8)).write(to: fileURL)
                store.setShowTooltips(false)
            case .missingOnDisk:
                try FileManager.default.removeItem(at: fileURL)
                store.setShowTooltips(false)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
            case .loadFailed:
                try FileManager.default.removeItem(at: fileURL)
                try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
                store.setShowTooltips(false)
                try FileManager.default.removeItem(at: fileURL)
            default:
                store.setShowTooltips(false)
            }
            XCTAssertEqual(store.persistenceBlockReason, reason)
            failWrite = false
            try original.write(to: fileURL, options: .atomic)
            let retryable = reason == .writerBusy || reason == .saveFailed
            XCTAssertEqual(store.retryBlockedPersistenceSave(), retryable)
            store.setFontScaleBodySize(16)
            if retryable {
                XCTAssertFalse(try makeStore().showTooltips())
            } else {
                XCTAssertEqual(try Data(contentsOf: fileURL), original, "\(reason)")
                XCTAssertFalse(store.recoverBlockedPersistenceAfterBackup())
            }
        }
    }

    func testFailedFirstCreationCannotReplaceAnotherStoresFile() throws {
        let first = try makeStore(fileStore: GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        XCTAssertEqual(first.persistenceBlockReason, .saveFailed)
        XCTAssertFalse(first.canReset)
        try makeStore().setFontScaleBodySize(18)
        let winner = try Data(contentsOf: fileURL)
        XCTAssertFalse(first.retryBlockedPersistenceSave())
        XCTAssertEqual(first.persistenceBlockReason, .changedOnDisk)
        XCTAssertEqual(try Data(contentsOf: fileURL), winner)
    }

    func testFontRefreshCannotAuthorizeAStaleSaveOrDiscardBlockedEdits() throws {
        let first = try makeStore()
        try makeStore().setFontScaleBodySize(16)
        let winner = try Data(contentsOf: fileURL)
        XCTAssertEqual(first.reloadFontScaleBodySizeFromDisk(), 16)
        first.setFontScaleBodySize(18)
        XCTAssertEqual(first.persistenceBlockReason, .changedOnDisk)
        XCTAssertNil(first.reloadFontScaleBodySizeFromDisk())
        XCTAssertEqual(first.fontScaleBodySize(), 18)
        XCTAssertEqual(try Data(contentsOf: fileURL), winner)
    }

    func testStartupMigrationPreservesACompletedChangeToIgnoreDefaults() throws {
        let writer = try makeStore()
        writer.setGlobalIgnoreDefaults("before/")
        let migration = GlobalSettingsFileStore(fileURL: fileURL)
        let document = try migration.load()

        writer.setGlobalIgnoreDefaults("after/")
        let winner = try Data(contentsOf: fileURL)
        XCTAssertEqual(try makeStore().globalIgnoreDefaults(), "after/")

        XCTAssertThrowsError(try migration.saveStartupMigrationPreservingUnknownFields(document, includeModelSelectionRepair: false))
        XCTAssertEqual(migration.blockReason, .changedOnDisk)
        XCTAssertEqual(try Data(contentsOf: fileURL), winner)
    }

    func testStartupMigrationHoldsTheLockAndAdvancesItsObservation() throws {
        _ = try makeStore()
        var root = try readJSONObject()
        root["unknown"] = "keep"
        try writeJSONObject(root)
        let competing = try makeStore()
        let migration = GlobalSettingsFileStore(fileURL: fileURL, now: { Date(timeIntervalSince1970: 0) }, atomicWriter: { data, url in
            if competing.persistenceBlockReason == nil {
                competing.setShowTooltips(false)
                XCTAssertEqual(competing.persistenceBlockReason, .writerBusy)
            }
            try data.write(to: url, options: .atomic)
        })
        let document = try migration.load()
        try migration.saveStartupMigrationPreservingUnknownFields(document, includeModelSelectionRepair: true)
        XCTAssertEqual(try readJSONObject()["unknown"] as? String, "keep")
        XCTAssertFalse(competing.retryBlockedPersistenceSave())
        XCTAssertEqual(competing.persistenceBlockReason, .changedOnDisk)
        try migration.save(document)
        XCTAssertTrue(try makeStore().showTooltips())
    }

    func testMigrationFailureBlocksTypedSavesUntilRelaunch() throws {
        _ = try makeStore()
        var root = try readJSONObject()
        root["unknown"] = "keep"
        root["scalarPreferences"] = [:]
        try writeJSONObject(root)
        let original = try Data(contentsOf: fileURL)
        var fail = true
        let store = try makeStore(fileStore: GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { data, url in
            if fail {
                throw CocoaError(.fileWriteNoPermission)
            }
            try data.write(to: url, options: .atomic)
        }))
        fail = false
        store.setShowTooltips(false)
        XCTAssertEqual(store.persistenceBlockReason, .loadFailed)
        XCTAssertFalse(store.retryBlockedPersistenceSave())
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertNil(try makeStore().persistenceBlockReason)
        XCTAssertEqual(try readJSONObject()["unknown"] as? String, "keep")
    }

    func testStartupMirrorsOnlyLoadedPreferencesAndBacksUpCorruptInput() throws {
        let suite = "GlobalSettingsPersistenceSafetyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func launch() {
            _ = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
        }
        let key = "telemetry.enabled"
        let winner = Data("{}".utf8)
        let competing = GlobalSettingsFileStore(fileURL: fileURL, now: {
            // The settings directory exists by the time the first write stamps its document.
            if FileManager.default.fileExists(atPath: self.fileURL.deletingLastPathComponent().path) {
                try? winner.write(to: self.fileURL)
            }
            return Date()
        })
        defaults.set(false, forKey: key)
        let provisional = GlobalSettingsStore(defaults: defaults, fileStore: competing)
        XCTAssertEqual(provisional.persistenceBlockReason, .changedOnDisk)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
        XCTAssertEqual(try Data(contentsOf: fileURL), winner)

        try FileManager.default.removeItem(at: fileURL)
        defaults.set(true, forKey: key)
        launch()
        XCTAssertNil(defaults.object(forKey: key))

        var root = try readJSONObject()
        var preferences = try XCTUnwrap(root["scalarPreferences"] as? [String: Any])
        preferences["telemetry"] = ["enabled": true]
        root["scalarPreferences"] = preferences
        root["schemaVersion"] = 4
        root["unknown"] = "keep"
        try writeJSONObject(root)
        let baseline = try Data(contentsOf: fileURL)
        launch()
        XCTAssertTrue(defaults.bool(forKey: key))
        XCTAssertEqual(try readJSONObject()["schemaVersion"] as? Int, 2)
        XCTAssertEqual(try readJSONObject()["unknown"] as? String, "keep")

        root["schemaVersion"] = 99
        try writeJSONObject(root)
        launch()
        XCTAssertTrue(defaults.bool(forKey: key))
        let corrupt = Data("{".utf8)
        try corrupt.write(to: fileURL)
        launch()
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
        let directory = fileURL.deletingLastPathComponent().appendingPathComponent("Backups")
        let backups = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(try Set(backups.map { try Data(contentsOf: $0) }), [baseline, corrupt])
    }

    func testBusyStartupLoadsSavedValuesAndCanSaveAfterRelease() throws {
        try makeStore().setShowTooltips(false)
        let store = try launchWithBusyLock()
        XCTAssertFalse(store.showTooltips())
        XCTAssertNil(store.persistenceBlockReason)

        store.setGlobalIgnoreDefaults("local/")
        let saved = try makeStore()
        XCTAssertEqual(saved.globalIgnoreDefaults(), "local/")
        XCTAssertFalse(saved.showTooltips())
    }

    func testBusyStartupRefusesAChangeAfterTheRead() throws {
        let writer = try makeStore()
        writer.setShowTooltips(false)
        let store = try launchWithBusyLock()
        writer.setGlobalIgnoreDefaults("winner/")
        let winner = try Data(contentsOf: fileURL)

        store.setShowTooltips(true)
        XCTAssertEqual(store.persistenceBlockReason, .changedOnDisk)
        XCTAssertEqual(try Data(contentsOf: fileURL), winner)
    }

    func testBusyStartupKeepsValuesWhenMigrationCannotWrite() throws {
        try makeStore().setShowTooltips(false)
        var root = try readJSONObject()
        var preferences = try XCTUnwrap(root["scalarPreferences"] as? [String: Any])
        preferences.removeValue(forKey: "fileSystem")
        root["scalarPreferences"] = preferences
        try writeJSONObject(root)
        let original = try Data(contentsOf: fileURL)

        let store = try launchWithBusyLock()
        XCTAssertFalse(store.showTooltips())
        XCTAssertEqual(store.persistenceBlockReason, .loadFailed)
        store.setShowTooltips(true)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    func testBusyStartupDefersNormalizationAndPreservesTheFile() throws {
        try makeStore().setShowTooltips(false)
        var root = try readJSONObject()
        root["schemaVersion"] = 4
        try writeJSONObject(root)
        let original = try Data(contentsOf: fileURL)
        let store = try launchWithBusyLock()
        XCTAssertFalse(store.showTooltips())
        XCTAssertEqual(store.persistenceBlockReason, .automaticSchemaNormalizationFailed)
        store.setShowTooltips(true)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.deletingLastPathComponent().appendingPathComponent("Backups").path))
    }

    func testBusyStartupLeavesCorruptInputAlone() throws {
        _ = try makeStore()
        let corrupt = Data("{".utf8)
        try corrupt.write(to: fileURL)
        let blocked = try launchWithBusyLock()
        XCTAssertEqual(blocked.persistenceBlockReason, .loadFailed)
        blocked.setShowTooltips(false)
        XCTAssertEqual(try Data(contentsOf: fileURL), corrupt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.deletingLastPathComponent().appendingPathComponent("Backups").path))
    }

    func testFallbackLastsUntilSuccessfulImport() throws {
        _ = try makeStore()
        var root = try readJSONObject()
        root["schemaLineage"] = "other"
        try writeJSONObject(root)
        let store = try makeStore()
        let workspaceID = UUID()
        XCTAssertTrue(store.codexHookApprovalStrictModeEnabled(workspaceID: nil))
        store.setCodexHookApprovalStrictModeOverride(false, for: workspaceID, commit: false)
        XCTAssertTrue(store.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID))

        XCTAssertTrue(store.importBlockedPersistenceAfterBackup())
        XCTAssertFalse(store.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID))
    }

    func testStartupUnderLockCannotSaveProvisionalDefaults() throws {
        var provisional: GlobalSettingsStore?
        let holder = GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { data, url in
            provisional = try self.makeStore(fileStore: GlobalSettingsFileStore(fileURL: url, startupLockWait: .zero))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            try data.write(to: url, options: .atomic)
        })
        try holder.save(GlobalSettingsDocument())
        let store = try XCTUnwrap(provisional)
        let winner = try Data(contentsOf: fileURL)
        store.setShowTooltips(false)
        XCTAssertEqual(store.persistenceBlockReason, .loadFailed)
        XCTAssertFalse(store.retryBlockedPersistenceSave())
        XCTAssertEqual(try Data(contentsOf: fileURL), winner)
    }

    func testRecoveryChecksForEditsBeforeBackupAndAgainBeforeReplacement() throws {
        _ = try makeStore()
        var root = try readJSONObject()
        root["schemaLineage"] = "other"
        try writeJSONObject(root)
        let blocked = try Data(contentsOf: fileURL)
        let winner = blocked + Data("\n".utf8)
        XCTAssertFalse(GlobalSettingsFileStore(fileURL: fileURL).performUserInitiatedCompatibleImport())
        XCTAssertEqual(try Data(contentsOf: fileURL), blocked)
        var backups: [Data] = []
        let files = GlobalSettingsFileStore(fileURL: fileURL, backupWriter: { data, _ in
            backups.append(data)
            try winner.write(to: self.fileURL, options: .atomic)
        })
        let store = try makeStore(fileStore: files)
        store.setShowTooltips(false)
        XCTAssertFalse(store.importBlockedPersistenceAfterBackup())
        XCTAssertEqual(backups, [blocked])
        XCTAssertEqual(store.persistenceBlockReason, .changedOnDisk)
        XCTAssertFalse(store.showTooltips())
        XCTAssertEqual(try Data(contentsOf: fileURL), winner)

        let reset = try makeStore()
        try blocked.write(to: fileURL)
        XCTAssertFalse(reset.recoverBlockedPersistenceAfterBackup())
        XCTAssertEqual(reset.persistenceBlockReason, .changedOnDisk)
        let directory = fileURL.deletingLastPathComponent().appendingPathComponent("Backups")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: fileURL), blocked)
    }

    func testFailedResetKeepsThePrimaryAndLiveEditsUntilSuccessfulRecovery() throws {
        _ = try makeStore()
        let original = Data(#"{"schemaVersion":99,"schemaLineage":"repoprompt-ce.global-settings"}"#.utf8)
        try original.write(to: fileURL)
        var fail = true
        let store = try makeStore(fileStore: GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { data, url in
            if fail {
                throw CocoaError(.fileWriteNoPermission)
            }
            try data.write(to: url, options: .atomic)
        }))
        store.setShowTooltips(false)
        XCTAssertFalse(store.recoverBlockedPersistenceAfterBackup())
        XCTAssertFalse(store.showTooltips())
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: fileURL.deletingLastPathComponent().appendingPathComponent("Backups"),
            includingPropertiesForKeys: nil
        ).first)
        XCTAssertEqual(try Data(contentsOf: backup), original)
        fail = false
        XCTAssertTrue(store.recoverBlockedPersistenceAfterBackup())
        XCTAssertFalse(try makeStore().showTooltips())
    }

    // MARK: - Round trips and global decomposition

    /// Round-trip + global decomposition for the OpenCode parameter-pin buckets. A profile
    /// field without a backing `GlobalDefaults` field mapped in **both**
    /// `globalAgentModelsProfile()` and `setGlobalAgentModelsProfile` is dropped on the next
    /// read, so both halves are asserted here.
    func testAgentModelParameterPinsSurviveCodecAndGlobalDecomposition() throws {
        let pin = ACPModelParameterSelection(
            providerID: .openCode,
            baseModelRaw: "ollama-cloud/kimi-k3",
            kind: .thinking,
            configID: "effort",
            valueRaw: "high"
        )
        let cbPin = ACPModelParameterSelection(
            providerID: .openCode,
            baseModelRaw: "ollama-cloud/kimi-k3",
            kind: .thinking,
            configID: "effort",
            valueRaw: "low"
        )
        let profile = AgentModelsSettingsProfile(
            contextBuilderAgentRaw: "openCode",
            contextBuilderModelsByAgent: ["openCode": "ollama-cloud/kimi-k3"],
            mcpAgentRoleOverrides: ["engineer": "openCode:ollama-cloud/kimi-k3"],
            mcpAgentRoleModelParameters: ["engineer": [pin]],
            contextBuilderModelParametersByAgent: ["openCode": [cbPin]]
        )

        // Codec round-trip.
        let encoded = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(AgentModelsSettingsProfile.self, from: encoded)
        XCTAssertEqual(decoded.mcpAgentRoleModelParameters?["engineer"], [pin])
        XCTAssertEqual(decoded.contextBuilderModelParametersByAgent?["openCode"], [cbPin])

        // Global decomposition: set → read through the backing GlobalDefaults store.
        let store = try makeStore()

        store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated)
        let readBack = store.globalAgentModelsProfile()
        XCTAssertEqual(readBack.mcpAgentRoleModelParameters?["engineer"], [pin])
        XCTAssertEqual(readBack.contextBuilderModelParametersByAgent?["openCode"], [cbPin])
    }

    /// Workspace-scope pins persist through the file store and reload with the workspace's
    /// effective profile, and the read predicate scopes to the persisted Context Builder agent.
    func testContextBuilderPinWorkspaceRoundTripScopesToPersistedAgentAndModel() throws {
        let workspaceID = UUID()
        let cbPin = makePin(valueRaw: "high")
        let store = try makeStore()

        store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        store.setAgentModelsContextBuilderModelParameter(
            .set(cbPin),
            agentRaw: "openCode",
            modelRaw: Self.modelRaw,
            scope: .workspace(workspaceID)
        )

        let effective = store.effectiveAgentModelsProfile(workspaceID: workspaceID)
        XCTAssertEqual(
            effective.contextBuilderModelParameterSelections(for: .openCode, modelRaw: Self.modelRaw),
            [cbPin]
        )
        // Eligibility requires the bucket's agent to be the persisted Context Builder agent:
        // another ACP agent with the same model raw reads nothing.
        XCTAssertEqual(
            effective.contextBuilderModelParameterSelections(for: .cursor, modelRaw: Self.modelRaw),
            []
        )

        // Reload from disk: the workspace bucket survives a fresh store.
        let reloaded = try makeStore()
        XCTAssertEqual(
            reloaded.effectiveAgentModelsProfile(workspaceID: workspaceID)
                .contextBuilderModelParameterSelections(for: .openCode, modelRaw: Self.modelRaw),
            [cbPin]
        )
    }

    // MARK: - Coherence and backing-state cleanup

    /// A role bucket survives only while its role override resolves to the same provider and
    /// canonical model; changing the override through the plain overrides setter drops the
    /// bucket through the shared coherence owner.
    func testRolePinBucketDropsWhenOverrideMovesToAnotherModel() throws {
        let store = try makeStore()
        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )
        XCTAssertEqual(store.globalAgentModelsProfile().mcpAgentRoleOverrides?["engineer"], "openCode:\(Self.modelRaw)")

        store.setAgentModelsMCPAgentRoleOverrides(
            ["engineer": "openCode:anthropic/claude-sonnet"],
            scope: .global
        )

        let profile = store.globalAgentModelsProfile()
        XCTAssertNil(profile.mcpAgentRoleModelParameters?["engineer"])
        XCTAssertEqual(profile.mcpAgentRoleOverrides?["engineer"], "openCode:anthropic/claude-sonnet")
    }

    /// A Context Builder bucket drops once the persisted Context Builder model moves. The
    /// profile value update defers to the construction/decode coherence boundary, so the
    /// user-facing guarantee is asserted where it is enforced: the save→load round trip.
    func testContextBuilderPinBucketDropsWhenPersistedModelChanges() throws {
        let cbPin = makePin(valueRaw: "high")
        let profile = AgentModelsSettingsProfile(
            contextBuilderAgentRaw: "openCode",
            contextBuilderModelsByAgent: ["openCode": Self.modelRaw],
            contextBuilderModelParametersByAgent: ["openCode": [cbPin]]
        )

        let store = try makeStore()
        store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated)
        XCTAssertNotNil(store.globalAgentModelsProfile().contextBuilderModelParametersByAgent?["openCode"])

        let changed = profile.replacingContextBuilderModel("anthropic/claude-sonnet", for: "openCode")
        store.setGlobalAgentModelsProfile(changed, contextBuilderWriteIntent: .userInitiated)

        let reloaded = try makeStore()
        let finalProfile = reloaded.globalAgentModelsProfile()
        XCTAssertEqual(finalProfile.contextBuilderModelsByAgent?["openCode"], "anthropic/claude-sonnet")
        XCTAssertNil(finalProfile.contextBuilderModelParametersByAgent?["openCode"])
    }

    /// Clearing pins removes the backing fields entirely (nil, not empty maps), so the saved
    /// JSON does not accumulate empty pin containers.
    func testClearingPinsRemovesBackingFieldsFromDisk() throws {
        let store = try makeStore()
        let roleSelection = AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw)
        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: roleSelection,
            scope: .global
        )
        store.setAgentModelsContextBuilderModelParameter(
            .set(makePin(valueRaw: "low")),
            agentRaw: "openCode",
            modelRaw: Self.modelRaw,
            scope: .global
        )
        let savedRoot = try readJSONObject()
        let savedGlobalDefaults = try XCTUnwrap(savedRoot["globalDefaults"] as? [String: Any])
        XCTAssertNotNil(savedGlobalDefaults["mcpAgentRoleModelParameters"])
        XCTAssertNotNil(savedGlobalDefaults["contextBuilderModelParametersByAgent"])

        store.setAgentModelsRoleModelParameter(
            .clear(makePin(valueRaw: "high").identity),
            roleRawValue: "engineer",
            displayedSelectionID: roleSelection,
            scope: .global
        )
        store.setAgentModelsContextBuilderModelParameter(
            .clear(makePin(valueRaw: "low").identity),
            agentRaw: "openCode",
            modelRaw: Self.modelRaw,
            scope: .global
        )

        let clearedRoot = try readJSONObject()
        let clearedGlobalDefaults = try XCTUnwrap(clearedRoot["globalDefaults"] as? [String: Any])
        XCTAssertNil(clearedGlobalDefaults["mcpAgentRoleModelParameters"])
        XCTAssertNil(clearedGlobalDefaults["contextBuilderModelParametersByAgent"])
    }

    // MARK: - No-op writes

    /// Re-committing the identical pin is a no-op: no save happens, so the file bytes (and the
    /// stamped `updatedAt`) are untouched. Without the guard, a no-op pin click would still
    /// claim Context Builder ownership and restamp the document.
    func testNoOpPinWriteLeavesFileBytesUntouched() throws {
        let store = try makeStore()
        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )
        store.setAgentModelsContextBuilderModelParameter(
            .set(makePin(valueRaw: "low")),
            agentRaw: "openCode",
            modelRaw: Self.modelRaw,
            scope: .global
        )
        let bytesAfterWrites = try Data(contentsOf: fileURL)

        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )
        store.setAgentModelsContextBuilderModelParameter(
            .set(makePin(valueRaw: "low")),
            agentRaw: "openCode",
            modelRaw: Self.modelRaw,
            scope: .global
        )

        XCTAssertEqual(try Data(contentsOf: fileURL), bytesAfterWrites)
    }

    // MARK: - Schema fences

    /// Pins stamp v8 (the pin fence); Context Builder scalar content stays baseline v2 (there
    /// is no v5 fence in this lineage), and a v5 same-lineage header is accepted. The frozen
    /// v1.0.28 codec rejects the pinned v8 file, which is the rollback boundary.
    func testParameterPinsStampV8WhileContextBuilderScalarsStayBaseline() throws {
        let contextBuilderDocument = GlobalSettingsDocument(
            scalarPreferences: GlobalScalarPreferences(
                contextBuilder: .init(
                    contextTokenBudget: 1234,
                    analysisTokenBudget: 5678,
                    enhancementMode: "balanced",
                    questionTimeoutSeconds: 91,
                    allowUIClarifyingQuestions: true,
                    allowMCPClarifyingQuestions: false,
                    followUpAnalysisEnabled: true
                )
            )
        )
        XCTAssertEqual(
            contextBuilderDocument.requiredSchemaVersion,
            GlobalSettingsDocument.baselineSchemaVersion
        )
        XCTAssertFalse(GlobalSettingsFileStore.shouldPreserveWithoutLoading(
            schemaVersion: 5,
            schemaLineage: GlobalSettingsDocument.schemaLineage
        ))

        let fileStore = GlobalSettingsFileStore(fileURL: fileURL)
        try fileStore.save(contextBuilderDocument)
        XCTAssertEqual(
            try readJSONObject()["schemaVersion"] as? Int,
            GlobalSettingsDocument.baselineSchemaVersion
        )

        let store = try makeStore()
        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )

        XCTAssertEqual(
            try readJSONObject()["schemaVersion"] as? Int,
            GlobalSettingsDocument.agentModelParameterPinsSchemaVersion
        )
        XCTAssertThrowsError(try FrozenV1028GlobalSettingsDocument.load(from: fileURL)) { error in
            XCTAssertEqual(
                error as? FrozenV1028GlobalSettingsDocument.CompatibilityError,
                .unsupportedFutureSchema(GlobalSettingsDocument.agentModelParameterPinsSchemaVersion)
            )
        }
    }

    /// Same-lineage v6 was written only by experimental builds: load rejects it, the bytes are
    /// preserved, and even an explicit compatible import is refused.
    func testSameLineageV6IsRejectedOnLoadAndRefusedByCompatibleImport() throws {
        let store = try makeStore()
        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )

        var v6Root = try readJSONObject()
        v6Root["schemaVersion"] = 6
        try writeJSONObject(v6Root)
        let v6Bytes = try Data(contentsOf: fileURL)

        let fileStore = GlobalSettingsFileStore(fileURL: fileURL)
        XCTAssertThrowsError(try fileStore.load()) { error in
            XCTAssertEqual(
                error as? GlobalSettingsFileStore.GlobalSettingsFileStoreError,
                .incompatibleSchema
            )
        }
        XCTAssertEqual(fileStore.blockReason, .incompatibleSchema)

        let blockedStore = try makeStore()
        XCTAssertEqual(blockedStore.persistenceBlockReason, .incompatibleSchema)
        XCTAssertEqual(try Data(contentsOf: fileURL), v6Bytes)

        XCTAssertFalse(fileStore.performUserInitiatedCompatibleImport())
        XCTAssertEqual(try Data(contentsOf: fileURL), v6Bytes)

        // Content that blocks a file by itself doesn't open the import to v6.
        setGlobalOracleRoster("x-ai/grok-code", in: &v6Root)
        try writeJSONObject(v6Root)
        let malformedV6Bytes = try Data(contentsOf: fileURL)
        XCTAssertFalse(try makeStore().importBlockedPersistenceAfterBackup())
        XCTAssertEqual(try Data(contentsOf: fileURL), malformedV6Bytes)

        v6Root["schemaVersion"] = GlobalSettingsDocument.currentSchemaVersion + 1
        try writeJSONObject(v6Root)
        let future = try Data(contentsOf: fileURL)
        XCTAssertFalse(try makeStore().importBlockedPersistenceAfterBackup())
        XCTAssertEqual(try Data(contentsOf: fileURL), future)
    }

    /// An old-writer regression to v2 that preserved the global pin content loads fine, and the
    /// next current-build save restamps v8 through the content-derived minimum.
    func testOldWriterV2FileWithGlobalPinsRestampsV8OnCurrentSave() throws {
        let store = try makeStore()
        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )

        var regressedRoot = try readJSONObject()
        regressedRoot["schemaVersion"] = 2
        try writeJSONObject(regressedRoot)

        let loaded = try GlobalSettingsFileStore(fileURL: fileURL).load()
        XCTAssertEqual(
            loaded.requiredSchemaVersion,
            GlobalSettingsDocument.agentModelParameterPinsSchemaVersion
        )

        let restampingStore = try makeStore()
        restampingStore.setAppearanceModeRaw("Dark")
        let restampedRoot = try readJSONObject()
        XCTAssertEqual(
            restampedRoot["schemaVersion"] as? Int,
            GlobalSettingsDocument.agentModelParameterPinsSchemaVersion
        )
        XCTAssertEqual(
            ((restampedRoot["scalarPreferences"] as? [String: Any])?["ui"] as? [String: Any])?["appearanceMode"]
                as? String,
            "Dark"
        )
        let pinBuckets = try XCTUnwrap(
            (restampedRoot["globalDefaults"] as? [String: Any])?["mcpAgentRoleModelParameters"] as? [String: Any]
        )
        XCTAssertNotNil(pinBuckets["engineer"])
    }

    // MARK: - Oracle rosters and unrepresentable content

    /// A saved Oracle roster, global or on a workspace, stamps the file at the roster's schema
    /// version and survives reloads, unrelated saves and whole-profile writes.
    func testOracleRostersSurviveReloadAndUnrelatedSaves() throws {
        let roster = ["x-ai/grok-code"]

        // A global list alone.
        try makeStore().setAppearanceModeRaw("Light")
        var root = try readJSONObject()
        setGlobalOracleRoster(roster, in: &root)
        try writeJSONObject(root)

        try makeStore().setAppearanceModeRaw("Dark")

        XCTAssertEqual(
            try readJSONObject()["schemaVersion"] as? Int,
            GlobalSettingsDocument.oracleRosterSchemaVersion
        )
        XCTAssertEqual(try makeStore().globalAgentModelsProfile().additionalOracleModelRaws, roster)

        // A list alone on a workspace that inherits the global settings. An empty global list
        // carries no roster and loads.
        try FileManager.default.removeItem(at: fileURL)
        let workspaceID = UUID()
        let inheritingStore = try makeStore()
        inheritingStore.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        inheritingStore.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useGlobalSettings)
        root = try readJSONObject()
        setGlobalOracleRoster([String](), in: &root)
        try setWorkspaceOracleRoster(roster, in: &root)
        try writeJSONObject(root)

        let reopenedStore = try makeStore()
        XCTAssertNil(reopenedStore.persistenceBlockReason)
        reopenedStore.setAppearanceModeRaw("Dark")

        XCTAssertEqual(
            try readJSONObject()["schemaVersion"] as? Int,
            GlobalSettingsDocument.oracleRosterSchemaVersion
        )
        XCTAssertEqual(
            try makeStore().workspaceAgentModelsProfile(for: workspaceID)?.additionalOracleModelRaws,
            roster
        )

        // Both lists beside parameter pins, carried through whole-profile writes.
        try FileManager.default.removeItem(at: fileURL)
        let globalRoster = ["future/unknown-model", "x-ai/grok-code", "x-ai/grok-code"]
        let workspaceRoster = ["x-ai/grok-code", "future/unknown-model", "x-ai/grok-code"]
        let seedingStore = try makeStore()
        seedingStore.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )
        seedingStore.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        root = try readJSONObject()
        setGlobalOracleRoster(globalRoster, in: &root)
        try writeJSONObject(root)

        let writingStore = try makeStore()
        var workspaceProfile = try XCTUnwrap(writingStore.workspaceAgentModelsProfile(for: workspaceID))
        workspaceProfile.additionalOracleModelRaws = workspaceRoster
        writingStore.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: workspaceProfile)
        writingStore.setGlobalAgentModelsProfile(
            writingStore.globalAgentModelsProfile()
                .replacingContextBuilderModel("anthropic/claude-sonnet", for: "openCode"),
            contextBuilderWriteIntent: .userInitiated
        )

        let reloadedStore = try makeStore()
        var globalProfile = reloadedStore.globalAgentModelsProfile()
        workspaceProfile = try XCTUnwrap(reloadedStore.workspaceAgentModelsProfile(for: workspaceID))
        XCTAssertEqual(globalProfile.additionalOracleModelRaws, globalRoster)
        XCTAssertEqual(workspaceProfile.additionalOracleModelRaws, workspaceRoster)
        XCTAssertEqual(globalProfile.contextBuilderModelsByAgent?["openCode"], "anthropic/claude-sonnet")
        XCTAssertEqual(
            try readJSONObject()["schemaVersion"] as? Int,
            GlobalSettingsDocument.agentModelParameterPinsSchemaVersion
        )

        // Once the lists and pins are cleared, only the workspace profile holds the version up.
        globalProfile.additionalOracleModelRaws = nil
        globalProfile.mcpAgentRoleModelParameters = nil
        workspaceProfile.additionalOracleModelRaws = nil
        workspaceProfile.mcpAgentRoleModelParameters = nil
        reloadedStore.setGlobalAgentModelsProfile(globalProfile, contextBuilderWriteIntent: .preserveExistingOwnership)
        reloadedStore.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: workspaceProfile)

        XCTAssertEqual(
            try readJSONObject()["schemaVersion"] as? Int,
            GlobalSettingsDocument.workspaceAgentModelsSchemaVersion
        )
    }

    /// The switch keeps its list and its value in both scopes, also through a write of the whole profile. An older
    /// build can still open the file.
    func testSwitchedOffOraclesStayOffWithoutRaisingTheSchemaVersion() throws {
        let roster = ["x-ai/grok-code"]
        let workspaceID = UUID()
        let store = try makeStore()
        store.setAdditionalOracleModelRaws(roster)
        store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        let version = try readJSONObject()["schemaVersion"] as? Int

        store.setAdditionalOraclesEnabled(false)
        let reopened = try makeStore()
        XCTAssertEqual(reopened.workspaceAgentModelsProfile(for: workspaceID)?.additionalOraclesEnabled, true)
        reopened.setGlobalAgentModelsProfile(
            reopened.globalAgentModelsProfile().replacingContextBuilderModel("anthropic/claude-sonnet", for: "openCode"),
            contextBuilderWriteIntent: .userInitiated
        )
        var workspace = try XCTUnwrap(reopened.workspaceAgentModelsProfile(for: workspaceID))
        workspace.additionalOraclesEnabled = false
        reopened.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: workspace)

        let saved = try makeStore()
        for profile in try [saved.globalAgentModelsProfile(), XCTUnwrap(saved.workspaceAgentModelsProfile(for: workspaceID))] {
            XCTAssertFalse(profile.additionalOraclesEnabled)
            XCTAssertEqual(profile.additionalOracleModelRaws, roster)
        }
        XCTAssertEqual(try readJSONObject()["schemaVersion"] as? Int, version)
        XCTAssertTrue(try JSONDecoder().decode(AgentModelsSettingsProfile.self, from: Data("{}".utf8)).additionalOraclesEnabled)
    }

    /// A roster that isn't a list of strings blocks the file with its bytes unchanged, so it is
    /// never read as "no roster" and overwritten. The compatible import keeps everything else.
    func testMalformedOracleRosterBlocksWithBytesUnchanged() throws {
        let mixedRoster: [Any] = ["x-ai/grok-code", 7]
        try assertContentBlockedAfterMutation { root in
            setGlobalOracleRoster(mixedRoster, in: &root)
        }
        try assertContentBlockedAfterMutation { root in
            try setWorkspaceOracleRoster(mixedRoster, in: &root)
        }

        // A plain string blocks in both places too, and the import decodes past it beside a valid
        // list in the other.
        let roster = ["x-ai/grok-code"]
        let importCases: [(global: Any, workspace: Any)] = [("x-ai/grok-code", roster), (roster, "x-ai/grok-code")]
        for lists in importCases {
            let (workspaceID, blockedBytes) = try assertContentBlockedAfterMutation { root in
                setGlobalOracleRoster(lists.global, in: &root)
                try setWorkspaceOracleRoster(lists.workspace, in: &root)
            }

            XCTAssertTrue(try makeStore().importBlockedPersistenceAfterBackup())

            let backups = try FileManager.default.contentsOfDirectory(
                at: fileURL.deletingLastPathComponent().appendingPathComponent("Backups"),
                includingPropertiesForKeys: nil
            )
            XCTAssertTrue(try backups.contains { try Data(contentsOf: $0) == blockedBytes })

            let imported = try makeStore()
            XCTAssertNil(imported.persistenceBlockReason)
            XCTAssertEqual(imported.globalAgentModelsProfile().additionalOracleModelRaws, lists.global as? [String])
            XCTAssertEqual(
                imported.workspaceAgentModelsProfile(for: workspaceID)?.additionalOracleModelRaws,
                lists.workspace as? [String]
            )
            XCTAssertEqual(
                imported.globalAgentModelsProfile().mcpAgentRoleModelParameters?["engineer"],
                [makePin(valueRaw: "high")]
            )
        }
    }

    /// Parameter structures naming a provider or kind this build cannot represent block, while
    /// an unadvertised effort `valueRaw` is valid stored intent and round-trips untouched.
    func testUnrepresentableParameterEnumsBlockWhileUnsupportedEffortValuesStayValidIntent() throws {
        try assertContentBlockedAfterMutation { root in
            var globalDefaults = root["globalDefaults"] as? [String: Any] ?? [:]
            globalDefaults["mcpAgentRoleModelParameters"] = [
                "engineer": [[
                    "providerID": "warpDrive",
                    "baseModelRaw": Self.modelRaw,
                    "kind": "thinking",
                    "configID": "effort",
                    "valueRaw": "high"
                ]]
            ]
            root["globalDefaults"] = globalDefaults
        }
        try assertContentBlockedAfterMutation { root in
            var globalDefaults = root["globalDefaults"] as? [String: Any] ?? [:]
            globalDefaults["contextBuilderModelParametersByAgent"] = [
                "openCode": [[
                    "providerID": "openCode",
                    "baseModelRaw": Self.modelRaw,
                    "kind": "vibe",
                    "configID": "effort",
                    "valueRaw": "high"
                ]]
            ]
            root["globalDefaults"] = globalDefaults
        }

        // An unsupported effort value is stored intent, not unrepresentable content: it saves,
        // reloads, and reads back exactly. Start from a clean document because the blocked
        // mutations above left the shared file unloadable.
        try? FileManager.default.removeItem(at: fileURL)
        let store = try makeStore()
        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "ultra")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )
        let reloaded = try makeStore()
        XCTAssertEqual(
            reloaded.globalAgentModelsProfile().mcpAgentRoleModelParameters?["engineer"],
            [makePin(valueRaw: "ultra")]
        )
    }

    // MARK: - Helpers

    private static let modelRaw = "ollama-cloud/kimi-k3"

    private var fileURL: URL {
        temporaryRoot.appendingPathComponent("Settings/globalSettings.json")
    }

    private func makePin(valueRaw: String) -> ACPModelParameterSelection {
        ACPModelParameterSelection(
            providerID: .openCode,
            baseModelRaw: Self.modelRaw,
            kind: .thinking,
            configID: "effort",
            valueRaw: valueRaw
        )
    }

    private func makeTemporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlobalSettingsPersistenceSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func launchWithBusyLock() throws -> GlobalSettingsStore {
        let descriptor = Darwin.open(fileURL.appendingPathExtension("lock").path, O_RDWR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try makeStore(fileStore: GlobalSettingsFileStore(fileURL: fileURL, startupLockWait: .zero))
    }

    private func makeStore(fileStore: GlobalSettingsFileStore? = nil) throws -> GlobalSettingsStore {
        let suiteName = "GlobalSettingsPersistenceSafetyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return GlobalSettingsStore(
            defaults: defaults,
            fileStore: fileStore ?? GlobalSettingsFileStore(fileURL: fileURL)
        )
    }

    /// A fresh store rejects the incompatible content. The stale store detects the
    /// edit first. Neither may replace the edited file.
    @discardableResult
    private func assertContentBlockedAfterMutation(
        _ mutate: (inout [String: Any]) throws -> Void
    ) throws -> (workspaceID: UUID, blockedBytes: Data) {
        try? FileManager.default.removeItem(at: fileURL)
        let workspaceID = UUID()
        let store = try makeStore()
        store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        store.setAgentModelsRoleModelParameter(
            .set(makePin(valueRaw: "high")),
            roleRawValue: "engineer",
            displayedSelectionID: AgentModelSelectionID(agentRaw: "openCode", modelRaw: Self.modelRaw),
            scope: .global
        )

        var root = try readJSONObject()
        try mutate(&root)
        try writeJSONObject(root)
        let blockedBytes = try Data(contentsOf: fileURL)

        let blockedAtLoad = try makeStore()
        XCTAssertEqual(blockedAtLoad.persistenceBlockReason, .incompatibleSchema)

        // `store` loaded the file before the mutation, so only the check before a save blocks it.
        for blockedStore in [blockedAtLoad, store] {
            blockedStore.setAppearanceModeRaw("Dark")
            XCTAssertEqual(blockedStore.persistenceBlockReason, blockedStore === store ? .changedOnDisk : .incompatibleSchema)
            XCTAssertEqual(try Data(contentsOf: fileURL), blockedBytes)
        }
        return (workspaceID, blockedBytes)
    }

    private func setGlobalOracleRoster(_ value: Any, in root: inout [String: Any]) {
        var scalarPreferences = root["scalarPreferences"] as? [String: Any] ?? [:]
        var modelSelection = scalarPreferences["modelSelection"] as? [String: Any] ?? [:]
        modelSelection["additionalOracleModels"] = value
        scalarPreferences["modelSelection"] = modelSelection
        root["scalarPreferences"] = scalarPreferences
    }

    /// Sets the roster on the document's only workspace profile.
    private func setWorkspaceOracleRoster(_ value: Any, in root: inout [String: Any]) throws {
        var agentModels = try XCTUnwrap(root["agentModelsSettingsByWorkspaceID"] as? [String: Any])
        let workspaceKey = try XCTUnwrap(agentModels.keys.first)
        var workspace = try XCTUnwrap(agentModels[workspaceKey] as? [String: Any])
        var profile = try XCTUnwrap(workspace["profile"] as? [String: Any])
        profile["additionalOracleModelRaws"] = value
        workspace["profile"] = profile
        agentModels[workspaceKey] = workspace
        root["agentModelsSettingsByWorkspaceID"] = agentModels
    }

    private func readJSONObject() throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL))
        return try XCTUnwrap(object as? [String: Any])
    }

    private func writeJSONObject(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: fileURL, options: .atomic)
    }
}
