import Foundation
import MCP
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

@MainActor
final class AppSettingsMCPServiceAgentModeSettingsTests: XCTestCase {
    func testCodexReasoningSummariesSettingListsReadsAndWrites() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        let service = AppSettingsMCPService(store: store)
        let key = "agent_mode.codex_reasoning_summaries_enabled"

        let listed = try await service.handleForTesting([
            "op": .string("list"),
            "group": .string("agent_mode"),
            "detailed": .bool(true)
        ])
        let settings = try XCTUnwrap(listed.objectValue?["settings"]?.arrayValue)
        let catalog = try XCTUnwrap(settings.first { $0.objectValue?["key"]?.stringValue == key })
        XCTAssertEqual(catalog.objectValue?["type"]?.stringValue, "boolean")
        XCTAssertEqual(catalog.objectValue?["value"]?.boolValue, false)

        let getDefault = try await service.handleForTesting([
            "op": .string("get"),
            "key": .string(key)
        ])
        XCTAssertEqual(getDefault.objectValue?["values"]?.objectValue?[key]?.boolValue, false)

        let setTrue = try await service.handleForTesting([
            "op": .string("set"),
            "key": .string(key),
            "value": .bool(true)
        ])
        XCTAssertEqual(setTrue.objectValue?["status"]?.stringValue, "ok")
        XCTAssertEqual(setTrue.objectValue?["old_value"]?.boolValue, false)
        XCTAssertEqual(setTrue.objectValue?["new_value"]?.boolValue, true)
        XCTAssertEqual(setTrue.objectValue?["changed"]?.boolValue, true)
        XCTAssertTrue(store.codexReasoningSummariesEnabled())

        let setFalse = try await service.handleForTesting([
            "op": .string("set"),
            "key": .string(key),
            "value": .bool(false)
        ])
        XCTAssertEqual(setFalse.objectValue?["old_value"]?.boolValue, true)
        XCTAssertEqual(setFalse.objectValue?["new_value"]?.boolValue, false)
        XCTAssertEqual(setFalse.objectValue?["changed"]?.boolValue, true)
        XCTAssertFalse(store.codexReasoningSummariesEnabled())
    }

    func testIdleProviderShutdownSettingDefaultsAndPersists() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fileURL = root.appendingPathComponent("globalSettings.json")
        let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
        let service = AppSettingsMCPService(store: store)
        let key = "agent_mode.idle_provider_shutdown_minutes"

        let listed = try await service.handleForTesting([
            "op": .string("list"),
            "group": .string("agent_mode"),
            "detailed": .bool(true)
        ])
        let settings = try XCTUnwrap(listed.objectValue?["settings"]?.arrayValue)
        let catalog = try XCTUnwrap(settings.first { $0.objectValue?["key"]?.stringValue == key })
        XCTAssertEqual(catalog.objectValue?["type"]?.stringValue, "number")
        XCTAssertEqual(catalog.objectValue?["value"]?.intValue, 5)

        let getDefault = try await service.handleForTesting([
            "op": .string("get"),
            "key": .string(key)
        ])
        XCTAssertEqual(getDefault.objectValue?["values"]?.objectValue?[key]?.intValue, 5)

        let set = try await service.handleForTesting([
            "op": .string("set"),
            "key": .string(key),
            "value": .int(15)
        ])
        XCTAssertEqual(set.objectValue?["status"]?.stringValue, "ok")
        XCTAssertEqual(set.objectValue?["old_value"]?.intValue, 5)
        XCTAssertEqual(set.objectValue?["new_value"]?.intValue, 15)
        XCTAssertEqual(set.objectValue?["changed"]?.boolValue, true)
        XCTAssertEqual(store.idleProviderShutdownMinutes(), 15)

        let persisted = try GlobalSettingsFileStore(fileURL: fileURL).load()
        XCTAssertEqual(persisted.scalarPreferences?.agentMode?.idleProviderShutdownMinutes, 15)
        let reloaded = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
        XCTAssertEqual(reloaded.idleProviderShutdownMinutes(), 15)
    }

    func testIdleProviderShutdownSettingRejectsInvalidValuesWithoutMutation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fileURL = root.appendingPathComponent("globalSettings.json")
        let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
        let service = AppSettingsMCPService(store: store)
        let key = "agent_mode.idle_provider_shutdown_minutes"

        func set(_ value: Value) async throws -> Value {
            try await service.handleForTesting([
                "op": .string("set"),
                "key": .string(key),
                "value": value
            ])
        }

        _ = try await set(.int(10))
        let fileBeforeInvalidWrites = try String(contentsOf: fileURL, encoding: .utf8)

        for (label, value) in [
            ("fraction", Value.double(1.5)),
            ("fraction string", .string("1.5")),
            ("negative", .int(-1)),
            ("above maximum", .int(121)),
            ("non-finite", .double(.infinity)),
            ("non-numeric string", .string("ten")),
            ("boolean", .bool(true)),
            ("null", .null)
        ] {
            do {
                _ = try await set(value)
                XCTFail("Expected \(label) to be rejected")
            } catch {}
            XCTAssertEqual(store.idleProviderShutdownMinutes(), 10, label)
            XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), fileBeforeInvalidWrites, label)
        }
        XCTAssertFalse(store.setIdleProviderShutdownMinutes(121))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), fileBeforeInvalidWrites)

        let disabled = try await set(.int(0))
        XCTAssertEqual(disabled.objectValue?["new_value"]?.intValue, 0)
        XCTAssertEqual(try GlobalSettingsFileStore(fileURL: fileURL).load().scalarPreferences?.agentMode?.idleProviderShutdownMinutes, 0)
        let reloaded = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
        XCTAssertEqual(reloaded.idleProviderShutdownMinutes(), 0)
    }

    func testAgentChatsPresentationPreferenceRemainsOutsideAppSettingsCatalog() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        let service = AppSettingsMCPService(store: store)
        let listed = try await service.handleForTesting([
            "op": .string("list"),
            "group": .string("agent_mode"),
            "detailed": .bool(true)
        ])
        let settings = try XCTUnwrap(listed.objectValue?["settings"]?.arrayValue)
        let keys = settings.compactMap { $0.objectValue?["key"]?.stringValue }
        let candidateKey = "agent_mode.show_compose_tabs_without_agent_sessions"
        XCTAssertFalse(keys.contains(candidateKey))

        for arguments: [String: Value] in [
            [
                "op": .string("get"),
                "key": .string(candidateKey)
            ],
            [
                "op": .string("set"),
                "key": .string(candidateKey),
                "value": .bool(true)
            ]
        ] {
            do {
                _ = try await service.handleForTesting(arguments)
                XCTFail("Expected \(candidateKey) to remain outside the app_settings catalog")
            } catch {
                XCTAssertTrue(
                    String(describing: error).contains("Unknown or unavailable app setting key '\(candidateKey)'."),
                    String(describing: error)
                )
            }
        }
    }

    func testCodexHookApprovalStrictModeIsHumanOnlyAndPersistsWorkspaceOverride() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fileURL = root.appendingPathComponent("globalSettings.json")
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: fileURL)
        )
        let workspaceID = UUID()

        XCTAssertFalse(store.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID))
        XCTAssertEqual(
            CodexHookApprovalWorkspaceSetting(
                workspaceOverride: store.codexHookApprovalStrictModeWorkspaceOverride(workspaceID: workspaceID)
            ),
            .appDefault
        )

        store.setGlobalCodexHookApprovalStrictModeEnabled(true)
        XCTAssertTrue(store.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID))
        XCTAssertNil(store.codexHookApprovalStrictModeWorkspaceOverride(workspaceID: workspaceID))

        for (setting, expectedEffectiveValue) in [
            (CodexHookApprovalWorkspaceSetting.dontRequireApproval, false),
            (.alwaysRequireApproval, true),
            (.appDefault, true)
        ] {
            store.setCodexHookApprovalStrictModeOverride(setting.workspaceOverride, for: workspaceID)
            XCTAssertEqual(
                CodexHookApprovalWorkspaceSetting(
                    workspaceOverride: store.codexHookApprovalStrictModeWorkspaceOverride(workspaceID: workspaceID)
                ),
                setting
            )
            XCTAssertEqual(store.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID), expectedEffectiveValue)
        }

        store.setCodexHookApprovalStrictModeOverride(
            CodexHookApprovalWorkspaceSetting.dontRequireApproval.workspaceOverride,
            for: workspaceID
        )
        let reloaded = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: fileURL)
        )
        XCTAssertTrue(reloaded.globalCodexHookApprovalStrictModeEnabled())
        XCTAssertEqual(reloaded.codexHookApprovalStrictModeWorkspaceOverride(workspaceID: workspaceID), false)
        XCTAssertFalse(reloaded.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID))

        let service = AppSettingsMCPService(store: reloaded)
        for key in [
            "agent_mode.codex_hook_approval_strict_mode_enabled",
            "agent_mode.codex_hook_approval_strict_mode_workspace_overrides"
        ] {
            do {
                _ = try await service.handleForTesting([
                    "op": .string("set"),
                    "key": .string(key),
                    "value": .bool(true)
                ])
                XCTFail("Expected human-only setting rejection for \(key)")
            } catch {
                let diagnostic = String(describing: error)
                XCTAssertTrue(diagnostic.contains("security-sensitive"), diagnostic)
                XCTAssertTrue(diagnostic.contains("human"), diagnostic)
            }
        }
    }

    func testHandoffInstructionsRemainOutsideAppSettingsCatalog() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        let service = AppSettingsMCPService(store: store)
        let candidateKey = "agent_mode.handoff_instructions"

        let listed = try await service.handleForTesting([
            "op": .string("list"),
            "group": .string("agent_mode"),
            "detailed": .bool(true)
        ])
        let settings = try XCTUnwrap(listed.objectValue?["settings"]?.arrayValue)
        let keys = settings.compactMap { $0.objectValue?["key"]?.stringValue }
        XCTAssertFalse(keys.contains(candidateKey))
        XCTAssertFalse(keys.contains { $0.localizedCaseInsensitiveContains("handoff") })

        for arguments: [String: Value] in [
            [
                "op": .string("get"),
                "key": .string(candidateKey)
            ],
            [
                "op": .string("set"),
                "key": .string(candidateKey),
                "value": .string("Must remain local")
            ]
        ] {
            do {
                _ = try await service.handleForTesting(arguments)
                XCTFail("Expected \(candidateKey) to remain outside the app_settings catalog")
            } catch {
                XCTAssertTrue(
                    String(describing: error).contains("Unknown or unavailable app setting key '\(candidateKey)'."),
                    String(describing: error)
                )
            }
        }

        XCTAssertEqual(store.agentSessionHandoffInstructions(), "")
    }

    func testModelSyncClearsAndEnablesPreserveDurableInvariant() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fileStore = GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        let store = GlobalSettingsStore(defaults: defaults, fileStore: fileStore)
        let service = AppSettingsMCPService(store: store)
        let model = AIModel.gpt54Pro.rawValue

        func set(_ key: String, _ value: Value) async throws -> Value {
            try await service.handleForTesting([
                "op": .string("set"),
                "key": .string(key),
                "value": value
            ])
        }

        let rejectedEnable = try await set("models.sync_chat_model_with_oracle", .bool(true))
        XCTAssertEqual(rejectedEnable.objectValue?["new_value"]?.boolValue, false)
        XCTAssertFalse(store.syncChatModelWithOracle())

        _ = try await set("models.planning_model", .string(model))
        _ = try await set("models.preferred_compose_model", .string(AIModel.claude4Sonnet.rawValue))
        let validEnable = try await set("models.sync_chat_model_with_oracle", .bool(true))
        XCTAssertEqual(validEnable.objectValue?["new_value"]?.boolValue, true)
        XCTAssertEqual(store.planningModelRaw(), model)
        XCTAssertEqual(store.preferredComposeModelRaw(), model)
        XCTAssertTrue(store.syncChatModelWithOracle())

        let clearedCompose = try await set("models.preferred_compose_model", .null)
        XCTAssertNil(clearedCompose.objectValue?["new_value"]?.stringValue)
        XCTAssertEqual(store.planningModelRaw(), model)
        XCTAssertNil(store.preferredComposeModelRaw())
        XCTAssertFalse(store.syncChatModelWithOracle())

        _ = try await set("models.preferred_compose_model", .string(model))
        _ = try await set("models.sync_chat_model_with_oracle", .bool(true))
        let clearedPlanning = try await set("models.planning_model", .null)
        XCTAssertNil(clearedPlanning.objectValue?["new_value"]?.stringValue)
        XCTAssertNil(store.planningModelRaw())
        XCTAssertEqual(store.preferredComposeModelRaw(), model)
        XCTAssertFalse(store.syncChatModelWithOracle())

        let persisted = try fileStore.load()
        XCTAssertNil(persisted.scalarPreferences?.modelSelection?.planningModel)
        XCTAssertEqual(persisted.scalarPreferences?.modelSelection?.preferredComposeModel, model)
        XCTAssertEqual(persisted.scalarPreferences?.modelSelection?.syncChatModelWithOracle, false)
    }

    private func settingsText(_ result: Value, raw: Bool = false) throws -> String {
        let blocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "app_settings",
            args: ["op": .string("set"), "_rawJSON": .bool(raw)],
            result: result,
            emitResources: false
        )
        guard case let .text(text, _, _) = try XCTUnwrap(blocks.first) else {
            XCTFail("Expected text from app_settings")
            return ""
        }
        return text
    }

    func testStaleSettingWarnsInBothRepliesWithoutAffectingUserDefaults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("globalSettings.json")
        let suite = "AppSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: url))
        let service = AppSettingsMCPService(store: store)
        let args: [String: Value] = ["op": .string("set"), "key": .string("ui.show_tooltips"), "value": .bool(false)]
        let writer = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: url))
        writer.setFontScaleBodySize(18)
        let winner = try Data(contentsOf: url)

        for changed in [true, false] {
            let result = try await service.handleForTesting(args)
            let response = try XCTUnwrap(result.objectValue)
            XCTAssertEqual(response["changed"]?.boolValue, changed)
            XCTAssertEqual(response["applied"]?.boolValue, changed)
            XCTAssertEqual(response["new_value"]?.boolValue, false)
            XCTAssertEqual(response["persistence_blocked"]?.boolValue, true)
            XCTAssertEqual(response["persistence_block_reason"]?.stringValue, "settings_changed_on_disk")
            let summary = try settingsText(result)
            let raw = try settingsText(result, raw: true)
            XCTAssertEqual(summary.components(separatedBy: "### Warning").count, 2)
            XCTAssertTrue(summary.contains("settings_changed_on_disk"))
            XCTAssertTrue(summary.contains("Quit and reopen"))
            XCTAssertEqual(try JSONDecoder().decode(Value.self, from: Data(raw.utf8)), result)
            XCTAssertEqual(try Data(contentsOf: url), winner)
        }

        let roster = try await service.handleForTesting([
            "op": .string("set"), "key": .string("models.additional_oracle_models"), "value": .array([.string("codex_custom_a")])
        ])
        XCTAssertTrue(try settingsText(roster).contains("settings_changed_on_disk"))
        XCTAssertEqual(try Data(contentsOf: url), winner)

        #if DEBUG
            let diagnostic = try await service.handleForTesting([
                "op": .string("set"),
                "key": .string("agent_mode.perf_diagnostics_enabled"),
                "value": .bool(true)
            ])
            XCTAssertTrue(defaults.bool(forKey: "enableAgentModePerfDiagnostics"))
            XCTAssertNil(diagnostic.objectValue?["persistence_warning"])
            XCTAssertFalse(try settingsText(diagnostic).contains("### Warning"))
        #endif
    }

    func testSetWarnsWhenGlobalSettingsPersistenceIsBlocked() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("globalSettings.json")
        let futureJSON = #"{"schemaVersion":999,"schemaLineage":"repoprompt-ce.global-settings","updatedAt":"2026-05-20T00:00:00Z","copySettingsByWorkspaceID":{},"chatSettingsByWorkspaceID":{},"globalDefaults":{},"scalarPreferences":{}}"#
        try Data(futureJSON.utf8).write(to: fileURL)

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: fileURL)
        )
        XCTAssertEqual(
            store.persistenceBlockReason,
            .unsupportedFutureSchema(onDiskVersion: 999, supportedVersion: GlobalSettingsDocument.currentSchemaVersion)
        )

        let service = AppSettingsMCPService(store: store)
        let key = "agent_mode.codex_reasoning_summaries_enabled"
        let result = try await service.handleForTesting([
            "op": .string("set"),
            "key": .string(key),
            "value": .bool(true)
        ])

        XCTAssertEqual(result.objectValue?["status"]?.stringValue, "ok")
        XCTAssertEqual(result.objectValue?["changed"]?.boolValue, true)
        XCTAssertEqual(result.objectValue?["new_value"]?.boolValue, true)
        XCTAssertEqual(result.objectValue?["persistence_blocked"]?.boolValue, true)
        XCTAssertEqual(result.objectValue?["persistence_block_reason"]?.stringValue, "unsupported_future_schema")
        XCTAssertTrue(result.objectValue?["persistence_warning"]?.stringValue?.contains("will not persist") ?? false)
        XCTAssertTrue(try settingsText(result).contains("unsupported_future_schema"))
        var withoutMessage = try XCTUnwrap(result.objectValue)
        withoutMessage.removeValue(forKey: "persistence_warning")
        XCTAssertTrue(try settingsText(.object(withoutMessage)).contains("Global settings couldn't be saved."))
        XCTAssertTrue(store.codexReasoningSummariesEnabled())
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), futureJSON)
    }

    func testSetReportsAutomaticSchemaNormalizationFailureWithoutTouchingOriginal() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("globalSettings.json")
        let falseV4JSON = #"{"schemaVersion":4,"schemaLineage":"repoprompt-ce.global-settings","updatedAt":"2026-05-20T00:00:00Z","copySettingsByWorkspaceID":{},"chatSettingsByWorkspaceID":{},"globalDefaults":{},"scalarPreferences":{}}"#
        try Data(falseV4JSON.utf8).write(to: fileURL)
        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(
                fileURL: fileURL,
                backupWriter: { _, _ in throw CocoaError(.fileWriteNoPermission) }
            )
        )
        let service = AppSettingsMCPService(store: store)

        let result = try await service.handleForTesting([
            "op": .string("set"),
            "key": .string("agent_mode.codex_reasoning_summaries_enabled"),
            "value": .bool(true)
        ])

        XCTAssertEqual(
            result.objectValue?["persistence_block_reason"]?.stringValue,
            "automatic_schema_normalization_failed"
        )
        let warning = try XCTUnwrap(result.objectValue?["persistence_warning"]?.stringValue)
        XCTAssertTrue(warning.contains("applied in memory"))
        XCTAssertTrue(warning.contains("original file is preserved"))
        XCTAssertTrue(warning.contains("explicit recovery"))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), falseV4JSON)
    }

    /// Reads report an unknown saved agent ID as stored, with no model, so clearing the model is a
    /// no-op. An explicit agent or model write then replaces the ID durably and keeps remembered models.
    func testContextBuilderAgentSetOfDisplayedFallbackReplacesUnknownStoredAgent() async throws {
        let claudeRaw = AgentProviderKind.claudeCode.rawValue
        let unknownRaw = "unknown-context-builder-agent"
        let rememberedModels = [unknownRaw: "unknown-remembered-model", claudeRaw: "haiku"]
        func seedUnknownAgent(in store: GlobalSettingsStore) {
            store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(
                    contextBuilderAgentRaw: unknownRaw,
                    contextBuilderModelsByAgent: rememberedModels
                ),
                contextBuilderWriteIntent: .userInitiated
            )
        }

        try await withContextBuilderSettings { store, service, _, _ in
            seedUnknownAgent(in: store)
            let get = try await service.handleForTesting([
                "op": .string("get"),
                "keys": .array([.string("context_builder.agent"), .string("context_builder.model")])
            ])
            let values = try XCTUnwrap(get.objectValue?["values"]?.objectValue)
            XCTAssertEqual(values["context_builder.agent"]?.stringValue, unknownRaw)
            XCTAssertEqual(values["context_builder.model"], .null)

            let clear = try await service.handleForTesting([
                "op": .string("set"),
                "key": .string("context_builder.model"),
                "value": .null
            ])
            XCTAssertEqual(clear.objectValue?["changed"]?.boolValue, false)
            XCTAssertEqual(clear.objectValue?["applied"]?.boolValue, false)
            XCTAssertEqual(store.globalAgentModelsProfile().contextBuilderAgentRaw, unknownRaw)
            XCTAssertEqual(store.globalAgentModelsProfile().contextBuilderModelsByAgent, rememberedModels)

            let options = try await service.handleForTesting([
                "op": .string("options"),
                "key": .string("context_builder.model")
            ])
            XCTAssertEqual(
                options.objectValue?["filters"]?.objectValue?["agent"]?.stringValue,
                claudeRaw,
                "implicit options target the model writer's agent"
            )
        }

        // `haiku` equals Claude's remembered model; the write still applies because the read was null.
        for (key, value) in [("context_builder.agent", claudeRaw), ("context_builder.model", "haiku")] {
            try await withContextBuilderSettings { store, service, defaults, fileURL in
                seedUnknownAgent(in: store)
                let set = try await service.handleForTesting([
                    "op": .string("set"),
                    "key": .string(key),
                    "value": .string(value)
                ])
                XCTAssertEqual(set.objectValue?["changed"]?.boolValue, true, key)
                XCTAssertEqual(set.objectValue?["applied"]?.boolValue, true, key)
                XCTAssertNil(set.objectValue?["persistence_blocked"], key)
                let reloaded = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
                for (phase, profile) in [
                    ("live", store.globalAgentModelsProfile()),
                    ("reloaded", reloaded.globalAgentModelsProfile())
                ] {
                    XCTAssertEqual(profile.contextBuilderAgentRaw, claudeRaw, "\(key), \(phase)")
                    XCTAssertEqual(profile.contextBuilderModelsByAgent, rememberedModels, "\(key), \(phase)")
                }
            }
        }

        // With no saved agent, a model write saves Claude as the agent and marks the choice user-set.
        try await withContextBuilderSettings { store, service, _, _ in
            XCTAssertNil(store.globalAgentModelsProfile().contextBuilderAgentRaw)
            XCTAssertFalse(store.hasUserSetGlobalContextBuilderAgentDefaults)
            let set = try await service.handleForTesting([
                "op": .string("set"),
                "key": .string("context_builder.model"),
                "value": .string("sonnet")
            ])
            XCTAssertEqual(set.objectValue?["new_value"]?.stringValue, "sonnet")
            let profile = store.globalAgentModelsProfile()
            XCTAssertEqual(profile.contextBuilderAgentRaw, claudeRaw)
            XCTAssertEqual(profile.contextBuilderModelsByAgent?[claudeRaw], "sonnet")
            XCTAssertTrue(store.hasUserSetGlobalContextBuilderAgentDefaults)
        }

        // With no saved agent, clearing the model clears Claude's slot, saves no agent, and marks the choice user-set.
        try await withContextBuilderSettings { store, service, _, _ in
            store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(
                    contextBuilderAgentRaw: nil,
                    contextBuilderModelsByAgent: [claudeRaw: "sonnet"]
                ),
                contextBuilderWriteIntent: .automaticSeed
            )
            XCTAssertFalse(store.hasUserSetGlobalContextBuilderAgentDefaults)
            let clear = try await service.handleForTesting([
                "op": .string("set"),
                "key": .string("context_builder.model"),
                "value": .null
            ])
            XCTAssertEqual(clear.objectValue?["changed"]?.boolValue, true)
            XCTAssertEqual(clear.objectValue?["applied"]?.boolValue, true)
            let profile = store.globalAgentModelsProfile()
            XCTAssertNil(profile.contextBuilderModelsByAgent?[claudeRaw])
            XCTAssertNil(profile.contextBuilderAgentRaw)
            XCTAssertTrue(store.hasUserSetGlobalContextBuilderAgentDefaults)
        }
    }

    /// A known agent that is unavailable stays the stored choice through both writers, and model
    /// writes change only that agent's slot.
    func testContextBuilderSettingsPreserveUnavailableStoredAgent() async throws {
        try await withContextBuilderSettings { store, service, defaults, fileURL in
            let cursorRaw = AgentProviderKind.cursor.rawValue
            XCTAssertFalse(
                AgentModelCatalog.isAgentAvailable(.cursor),
                "Precondition: the default availability context marks Cursor unavailable"
            )
            var expectedModels = [
                AgentProviderKind.claudeCode.rawValue: "haiku",
                AgentProviderKind.codexExec.rawValue: "codex-remembered-model"
            ]
            store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(
                    contextBuilderAgentRaw: AgentProviderKind.claudeCode.rawValue,
                    contextBuilderModelsByAgent: expectedModels
                ),
                contextBuilderWriteIntent: .userInitiated
            )

            func set(_ key: String, _ value: Value) async throws -> Value {
                try await service.handleForTesting(["op": .string("set"), "key": .string(key), "value": value])
            }
            @MainActor func assertStoredCursor(
                models: [String: String],
                in store: GlobalSettingsStore,
                service: AppSettingsMCPService,
                _ phase: String
            ) async throws {
                let profile = store.globalAgentModelsProfile()
                XCTAssertEqual(profile.contextBuilderAgentRaw, cursorRaw, phase)
                XCTAssertEqual(profile.contextBuilderModelsByAgent, models, phase)
                let get = try await service.handleForTesting([
                    "op": .string("get"),
                    "keys": .array([.string("context_builder.agent"), .string("context_builder.model")])
                ])
                let values = try XCTUnwrap(get.objectValue?["values"]?.objectValue, phase)
                XCTAssertEqual(values["context_builder.agent"]?.stringValue, cursorRaw, phase)
                XCTAssertEqual(values["context_builder.model"], models[cursorRaw].map(Value.string) ?? .null, phase)
            }

            let setAgent = try await set("context_builder.agent", .string(cursorRaw))
            XCTAssertEqual(setAgent.objectValue?["new_value"]?.stringValue, cursorRaw)
            expectedModels[cursorRaw] = AgentModel.cursorAuto.rawValue
            try await assertStoredCursor(models: expectedModels, in: store, service: service, "after set agent")

            let setModel = try await set("context_builder.model", .string("cursor-custom-model"))
            XCTAssertEqual(setModel.objectValue?["changed"]?.boolValue, true)
            expectedModels[cursorRaw] = "cursor-custom-model"
            try await assertStoredCursor(models: expectedModels, in: store, service: service, "after set model")

            let clear = try await set("context_builder.model", .null)
            XCTAssertEqual(clear.objectValue?["changed"]?.boolValue, true)
            expectedModels[cursorRaw] = nil
            try await assertStoredCursor(models: expectedModels, in: store, service: service, "after clear")

            let reloaded = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
            try await assertStoredCursor(
                models: expectedModels,
                in: reloaded,
                service: AppSettingsMCPService(store: reloaded, notificationCenter: NotificationCenter()),
                "after reload"
            )
        }
    }

    func testAdditionalOraclesKeepTheirOrderAndLeaveWorkspaceOverridesAlone() async throws {
        try await withContextBuilderSettings { store, service, defaults, file in
            let workspace = UUID()
            let local = ["codex_custom_workspace"]
            store.setWorkspaceAgentModelsProfile(workspaceID: workspace, profile: .init(additionalOracleModelRaws: local))
            let key = "models.additional_oracle_models"
            func set(_ value: Value) async throws -> Value {
                try await service.handleForTesting(["op": .string("set"), "key": .string(key), "value": value])
            }
            @MainActor func reload() -> GlobalSettingsStore {
                GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: file))
            }

            let ids = ["codex_custom_a", "openai_custom_b", "codex_custom_a"]
            let value = Value.array(ids.map(Value.string))
            let changed = try await set(value)
            XCTAssertEqual(changed.objectValue?["new_value"], value)
            let text = try settingsText(changed)
            XCTAssertEqual(text.components(separatedBy: ids[0]).count, 3)
            XCTAssertTrue(text.contains(ids[1]))
            let read = try await service.handleForTesting(["op": .string("get"), "key": .string(key)])
            XCTAssertEqual(read.objectValue?["values"]?.objectValue?[key], value)
            XCTAssertEqual(reload().globalAgentModelsProfile().additionalOracleModelRaws, ids)
            XCTAssertEqual(reload().effectiveAgentModelsProfile(workspaceID: workspace).additionalOracleModelRaws, local)

            let toggle = "models.additional_oracles_enabled"
            let on = try await service.handleForTesting(["op": .string("get"), "key": .string(toggle)])
            XCTAssertEqual(on.objectValue?["values"]?.objectValue?[toggle], .bool(true))
            _ = try await service.handleForTesting(["op": .string("set"), "key": .string(toggle), "value": .bool(false)])
            XCTAssertFalse(reload().globalAgentModelsProfile().additionalOraclesEnabled)
            XCTAssertEqual(reload().globalAgentModelsProfile().additionalOracleModelRaws, ids)
            XCTAssertTrue(reload().effectiveAgentModelsProfile(workspaceID: workspace).additionalOraclesEnabled)

            let before = try Data(contentsOf: file)
            let invalid: [Value] = [
                .null, .string("codex_custom_a"), .array([.string(" ")]), .array([.int(1)]),
                .array(Array(repeating: .string(ids[0]), count: 5)),
                .array([.string(ids[0]), .string("codex_custom_gpt-6.3-astra-persistent")])
            ]
            for bad in invalid {
                do {
                    _ = try await set(bad)
                    XCTFail("Saved \(bad)")
                } catch {
                    XCTAssertTrue("\(error)".contains(key))
                }
                XCTAssertEqual(store.globalAgentModelsProfile().additionalOracleModelRaws, ids)
                XCTAssertEqual(try Data(contentsOf: file), before)
            }

            let cleared = try await set(.array([]))
            XCTAssertEqual(cleared.objectValue?["new_value"], .array([]))
            XCTAssertNil(reload().globalAgentModelsProfile().additionalOracleModelRaws)
            XCTAssertEqual(reload().effectiveAgentModelsProfile(workspaceID: workspace).additionalOracleModelRaws, local)
        }
    }

    /// A Codex model whose effort is scoped to one chat can't be a saved default: the three saved model
    /// keys refuse it in both raw forms, Fast included, also before a model list advertises it, and
    /// their options leave it out. An ordinary Codex model still saves, and so does another
    /// provider's model with the same name.
    func testSavedModelKeysRefuseAndOmitPersistentCodexModels() async throws {
        let discovery = CodexDiscoveryTestState.capture()
        defer { discovery.restore() }
        CodexDiscoveryTestState.setDiscoveredModels([CodexDiscoveryTestState.remoteModel(
            "gpt-6.3-astra",
            efforts: ["low", "high", "persistent"],
            defaultEffort: "low",
            isDefault: true
        )])
        let codexRaw = AgentProviderKind.codexExec.rawValue

        try await withContextBuilderSettings { store, service, _, _ in
            store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(
                    contextBuilderAgentRaw: codexRaw,
                    contextBuilderModelsByAgent: [codexRaw: "gpt-6.3-astra-high"]
                ),
                contextBuilderWriteIntent: .userInitiated
            )
            func set(_ key: String, _ raw: String) async throws -> Value {
                try await service.handleForTesting(["op": .string("set"), "key": .string(key), "value": .string(raw)])
            }
            func optionValues(_ key: String) async throws -> [String] {
                let result = try await service.handleForTesting([
                    "op": .string("options"),
                    "key": .string(key),
                    "agent": .string(codexRaw),
                    "limit": .int(200)
                ])
                return try XCTUnwrap(result.objectValue?["options"]?.arrayValue).compactMap {
                    $0.objectValue?["value"]?.stringValue
                }
            }

            let composeBefore = store.preferredComposeModelRaw()
            let planningBefore = store.planningModelRaw()
            for (key, raw) in [
                ("context_builder.model", "gpt-6.3-astra-persistent"),
                ("context_builder.model", "gpt-6.3-astra-fast-persistent"),
                ("models.preferred_compose_model", "codex_custom_gpt-6.3-astra-persistent"),
                ("models.planning_model", "codex_custom_gpt-6.3-astra-fast-persistent"),
                ("models.planning_model", "codex_custom_gpt-7-astra-persistent")
            ] {
                do {
                    _ = try await set(key, raw)
                    XCTFail("\(key) saved \(raw)")
                } catch {
                    XCTAssertTrue("\(error)".contains("can't be a saved default"), "\(key) \(raw): \(error)")
                }
            }
            XCTAssertEqual(store.globalAgentModelsProfile().contextBuilderModelsByAgent?[codexRaw], "gpt-6.3-astra-high")
            XCTAssertEqual(store.preferredComposeModelRaw(), composeBefore)
            XCTAssertEqual(store.planningModelRaw(), planningBefore)

            _ = try await set("context_builder.model", "gpt-6.3-astra-fast-high")
            _ = try await set("models.planning_model", "codex_custom_gpt-6.3-astra-high")
            XCTAssertEqual(store.globalAgentModelsProfile().contextBuilderModelsByAgent?[codexRaw], "gpt-6.3-astra-fast-high")
            XCTAssertEqual(store.planningModelRaw(), "codex_custom_gpt-6.3-astra-high")
            let otherProviderRaw = "openrouter_custom_acme/reasoner-persistent"
            _ = try await set("models.planning_model", otherProviderRaw)
            XCTAssertEqual(store.planningModelRaw(), otherProviderRaw)

            let builderOptions = try await optionValues("context_builder.model")
            XCTAssertTrue(builderOptions.contains("gpt-6.3-astra-high"), "\(builderOptions)")
            XCTAssertFalse(builderOptions.contains { $0.contains("persistent") }, "\(builderOptions)")
            let chatOptions = try await optionValues("models.planning_model")
            XCTAssertTrue(chatOptions.contains("codex_custom_gpt-6.3-astra-high"), "\(chatOptions)")
            XCTAssertFalse(chatOptions.contains { $0.contains("persistent") }, "\(chatOptions)")

            let rosterKey = "models.additional_oracle_models"
            let roster = try await service.handleForTesting([
                "op": .string("options"), "key": .string(rosterKey), "agent": .string(codexRaw)
            ])
            let options = try XCTUnwrap(roster.objectValue?["options"]?.arrayValue)
            let choice = try XCTUnwrap(options.first?.objectValue?["value"])
            let saved = try await service.handleForTesting(["op": .string("set"), "key": .string(rosterKey), "value": choice])
            XCTAssertEqual(saved.objectValue?["new_value"], choice)
            XCTAssertEqual(choice.arrayValue?.count, 1)

            let cursorRaw = AgentProviderKind.cursor.rawValue
            _ = try await set("context_builder.agent", cursorRaw)
            _ = try await set("context_builder.model", "gpt-6.3-astra-persistent")
            XCTAssertEqual(
                store.globalAgentModelsProfile().contextBuilderModelsByAgent?[cursorRaw],
                "gpt-6.3-astra-persistent"
            )
        }
    }

    func testOracleModelOptionsListAntigravityOnlyWhileItIsConnected() async throws {
        let registry = AgentACPModelRegistry.shared
        registry.test_reset(providerID: .antigravity)
        defer { registry.test_reset(providerID: .antigravity) }
        let saved = AgentModelOption(
            rawValue: "gemini-saved-high",
            displayName: "Gemini Saved",
            description: nil,
            isPlaceholderDefault: false,
            isProviderDefault: false
        )
        registry.updateDiscoveredModels(
            ACPDiscoveredSessionModels(options: [saved], currentModelRaw: nil),
            for: .antigravity
        )
        // After a relaunch the list is only in the store.
        registry.test_clearMemoryPreservingStore(providerID: .antigravity)

        try await withContextBuilderSettings { _, service, _, _ in
            for (connected, expected) in [(true, ["antigravity_custom_gemini-saved-high"]), (false, [])] {
                setAntigravityConnected(connected)
                let result = try await service.handleForTesting([
                    "op": .string("options"), "key": .string("models.planning_model"), "limit": .int(200)
                ])
                let options = try XCTUnwrap(result.objectValue?["options"]?.arrayValue)
                let values = options.compactMap { $0.objectValue?["value"]?.stringValue }
                XCTAssertEqual(values.filter { $0.hasPrefix("antigravity_") }, expected, "connected: \(connected)")
                XCTAssertTrue(values.contains { !$0.hasPrefix("antigravity_") }, "connected: \(connected)")
            }
        }
    }

    /// An isolated store and `app_settings` service. `defaults` and the settings file URL let a test
    /// reload the store with `GlobalSettingsStore(defaults:fileStore:)`.
    private func withContextBuilderSettings(
        _ body: (GlobalSettingsStore, AppSettingsMCPService, UserDefaults, URL) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsMCPServiceAgentModeSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "AppSettingsMCPServiceAgentModeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fileURL = root.appendingPathComponent("globalSettings.json")
        let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
        try await body(store, AppSettingsMCPService(store: store, notificationCenter: NotificationCenter()), defaults, fileURL)
    }
}
