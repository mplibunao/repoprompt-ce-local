import Combine
import Foundation
@testable import RepoPromptApp
import XCTest

/// Every store here reads and writes its own `UserDefaults` suite, never the user's saved list.
@MainActor
final class ClaudeDiscoveredModelTests: XCTestCase {
    /// Shaped like the list Claude Code 2.1.358 reported: five alias rows and no concrete row.
    private static let aliasOnlyJSON = """
    [
      {"value": "default", "resolvedModel": "claude-opus-5-6", "displayName": "Default (recommended)", "description": "Opus 5.6",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "opus", "resolvedModel": "claude-opus-5-6", "displayName": "Opus", "description": "Opus 5.6",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "fable", "resolvedModel": "claude-fable-5-2", "displayName": "Fable", "description": "Fable 5.2",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "sonnet", "resolvedModel": "claude-sonnet-5-6", "displayName": "Sonnet", "description": "Sonnet 5.6",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "haiku", "resolvedModel": "claude-haiku-5-5", "displayName": "Haiku", "description": "Haiku 5.5",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]}
    ]
    """

    /// Made-up models, so a later built-in model can't change what these tests expect: one that
    /// advertises two efforts, one that advertises none, and the `opus` alias at 5.6.
    private static let discoveryJSON = """
    [
      {"value": "opus", "resolvedModel": "claude-opus-5-6", "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "claude-opus-9-1", "description": "Next Opus", "supportedEffortLevels": ["low", "high"]},
      {"value": "claude-fable-9-2", "description": "Next Fable", "supportsEffort": false}
    ]
    """

    private let storageKey = ClaudeDiscoveredModelStore.storageKey
    private let availability = AgentModelCatalog.AvailabilityContext(codexAvailable: false, openCodeAvailable: false)

    /// A one-model report for a made-up ID, so a test doesn't depend on which models the app ships.
    private static func unshippedReport(_ id: String) -> String {
        #"[{"value": "\#(id)", "supportedEffortLevels": ["high"]}]"#
    }

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "ClaudeDiscoveredModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    /// Runs `body` with its own store bound as the current one, holding `json` when one is given.
    private func withStore<T>(_ json: String?, _ body: () throws -> T) throws -> T {
        let store = try ClaudeDiscoveredModelStore(defaults: makeDefaults())
        if let json {
            store.accept(modelsJSON: json, reportedAt: .now)
            XCTAssertFalse(store.models.entries.isEmpty, "The fixture must add models")
        }
        return try ClaudeDiscoveredModelStore.$current.withValue(store, operation: body)
    }

    func testAliasOnlyReportAddsOnlyUnshippedModels() throws {
        let models = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: Self.aliasOnlyJSON))
        XCTAssertEqual(models.entries, [
            .init(id: "claude-haiku-5-5", displayName: "Haiku 5.5", description: "Haiku 5.5", efforts: [.low, .medium, .high, .xhigh, .max])
        ])
        XCTAssertEqual(models.aliasVersions, ["opus": "5.6", "fable": "5.2", "sonnet": "5.6", "haiku": "5.5"])
        XCTAssertEqual(models.displayName(forBaseModelRaw: "opus"), "Opus Latest (5.6)")
        XCTAssertNil(models.displayName(forBaseModelRaw: "opus[1m]"), "No opus[1m] row was reported")

        let crossFamily = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: #"[{"value": "opus", "resolvedModel": "claude-sonnet-5-5"}]"#))
        XCTAssertEqual(crossFamily, ClaudeDiscoveredModels(), "An alias that resolves to another family gets no version")
    }

    func testLastUsableListSurvivesBadReportsAndRelaunch() throws {
        let defaults = try makeDefaults()
        let store = ClaudeDiscoveredModelStore(defaults: defaults)
        XCTAssertEqual(store.models, ClaudeDiscoveredModels())
        XCTAssertNil(defaults.string(forKey: storageKey), "Reading must not write")

        let start = ContinuousClock.now
        store.accept(modelsJSON: Self.unshippedReport("claude-opus-9-0"), reportedAt: start)
        let expected = store.models
        XCTAssertEqual(expected.entries.map(\.id), ["claude-opus-9-0"])
        let saved = try XCTUnwrap(defaults.string(forKey: storageKey))

        let unusable = [
            "",
            "{}",
            "[]",
            "not json",
            #"[{"value": "opus", "displayName": "Opus"}]"#,
            #"[{"value": "glm-5.1"}]"#,
            #"[{"value": "claude-opus-9-9", "disabled": true}]"#
        ]
        for (offset, json) in unusable.enumerated() {
            store.accept(modelsJSON: json, reportedAt: start.advanced(by: .seconds(offset + 1)))
            XCTAssertEqual(store.models, expected, json)
        }
        XCTAssertEqual(defaults.string(forKey: storageKey), saved)
        XCTAssertEqual(ClaudeDiscoveredModelStore(defaults: defaults).models, expected, "A new process restores the saved list")

        defaults.set("not json", forKey: storageKey)
        XCTAssertEqual(ClaudeDiscoveredModelStore(defaults: defaults).models, ClaudeDiscoveredModels())
        XCTAssertEqual(defaults.string(forKey: storageKey), "not json", "Reading a malformed list must not rewrite it")
    }

    func testOlderReportCannotReplaceNewerList() throws {
        let defaults = try makeDefaults()
        let store = ClaudeDiscoveredModelStore(defaults: defaults)
        var sends = 0
        let subscription = store.changes.sink { sends += 1 }
        defer { subscription.cancel() }

        let older = Self.unshippedReport("claude-opus-9-0")
        let newer = Self.unshippedReport("claude-opus-9-1")
        let start = ContinuousClock.now
        store.accept(modelsJSON: older, reportedAt: start)
        store.accept(modelsJSON: newer, reportedAt: start.advanced(by: .seconds(2)))
        store.accept(modelsJSON: older, reportedAt: start)
        XCTAssertEqual(store.models.entries.map(\.id), ["claude-opus-9-1"], "A replayed old snapshot is ignored")

        store.accept(modelsJSON: newer, reportedAt: start.advanced(by: .seconds(4)))
        store.accept(modelsJSON: older, reportedAt: start.advanced(by: .seconds(3)))
        XCTAssertEqual(store.models.entries.map(\.id), ["claude-opus-9-1"], "An identical newer report still advances the receipt time")

        XCTAssertEqual(sends, 2, "Only the two reports that changed the list notify")
        XCTAssertEqual(ClaudeDiscoveredModelStore(defaults: defaults).models, store.models, "The saved list is the newest one")
    }

    func testAgentCatalogOffersOnlyAdvertisedEfforts() throws {
        for variants in [true, false] {
            let options = { AgentModelCatalog.options(for: .claudeCode, availability: self.availability, includeClaudeEffortVariants: variants) }
            let builtIn = try withStore(nil, options)
            let merged = try withStore(Self.discoveryJSON, options)
            XCTAssertEqual(merged.prefix(builtIn.count).map(\.rawValue), builtIn.map(\.rawValue), "Built-in rows keep their order")
            XCTAssertEqual(
                merged.dropFirst(builtIn.count).map(\.rawValue),
                variants ? ["claude-opus-9-1:low", "claude-opus-9-1:high", "claude-fable-9-2"] : ["claude-opus-9-1", "claude-fable-9-2"]
            )
        }

        let defaultRaw = { AgentModelCatalog.defaultModelRaw(for: .claudeCode, availability: self.availability) }
        XCTAssertEqual(try withStore(Self.discoveryJSON, defaultRaw), try withStore(nil, defaultRaw))

        try withStore(Self.discoveryJSON) {
            // Bare rows, so the menu asks the catalog which efforts each model supports.
            let menu = AgentModelCatalog.claudeMenu(
                for: AgentModelCatalog.options(for: .claudeCode, availability: availability, includeClaudeEffortVariants: false),
                agentKind: .claudeCode
            )
            let opus = try XCTUnwrap(menu.groups.first { $0.baseModelRaw == "claude-opus-9-1" })
            XCTAssertEqual(opus.displayName, "Opus 9.1")
            XCTAssertEqual(opus.options.map(\.rawValue), ["claude-opus-9-1:low", "claude-opus-9-1:high"])
            XCTAssertEqual(menu.groups.first { $0.baseModelRaw == "claude-fable-9-2" }?.options.map(\.rawValue), ["claude-fable-9-2"])

            let listed = try XCTUnwrap(AgentModelCatalog.discoveryAgents(availability: availability).first { $0.agent == .claudeCode })
            let targets = { (id: String) in listed.models.first { $0.id == id }?.startTargets.map(\.modelRaw) }
            XCTAssertEqual(targets("claude-opus-9-1"), ["claude-opus-9-1:low", "claude-opus-9-1:high"])
            XCTAssertEqual(targets("claude-fable-9-2"), ["claude-fable-9-2"])

            let aliasRow = AgentModelCatalog.options(for: .claudeCode, availability: availability).first { $0.rawValue == "opus:high" }
            XCTAssertEqual(aliasRow?.displayName, "Opus Latest (5.6) High")
            XCTAssertEqual(AgentModelCatalog.displayName(for: "opus:high", agentKind: .claudeCode, availability: availability), "Opus Latest (5.6) High")
        }

        let compatible = AgentModelCatalog.AvailabilityContext(zaiConfigured: true, kimiConfigured: true, customClaudeCompatibleConfigured: true)
        for agent in [AgentProviderKind.claudeCodeGLM, .kimiCode, .customClaudeCompatible] {
            let options = { AgentModelCatalog.options(for: agent, availability: compatible) }
            let without = try withStore(nil, options)
            XCTAssertFalse(without.isEmpty, agent.rawValue)
            XCTAssertEqual(try withStore(Self.discoveryJSON, options), without, "Native discoveries never reach \(agent.rawValue)")
        }
    }

    func testOracleCatalogRoundTripsDiscoveredModels() throws {
        let (builtIn, plainAliasName) = try withStore(nil) {
            (ClaudeCodeAIModelCatalog.modelsForPicker(), AIModel.claudeCodeOpus.displayName)
        }
        XCTAssertEqual(plainAliasName, "Claude Code Opus Latest")

        try withStore(Self.discoveryJSON) {
            let merged = ClaudeCodeAIModelCatalog.modelsForPicker()
            XCTAssertEqual(Array(merged.prefix(builtIn.count)), builtIn)
            let added = Array(merged.dropFirst(builtIn.count))
            XCTAssertEqual(added.map(\.rawValue), [
                "claude_code__claude-opus-9-1", "claude_code__claude-opus-9-1:low", "claude_code__claude-opus-9-1:high",
                "claude_code__claude-fable-9-2"
            ])
            for model in added {
                XCTAssertEqual(AIModel.fromModelName(model.rawValue), model, model.rawValue)
            }
            XCTAssertEqual(AIModel.claudeCodeModel(specifier: "claude-opus-9-1:high").displayName, "Claude Code Opus 9.1 High")

            let groups = ClaudeCodeAIModelCatalog.menu(for: merged).groups
            XCTAssertEqual(groups.suffix(2).map(\.displayName), ["Fable 9.2", "Opus 9.1"], "Discovered groups follow the built-in ones, by name")
            XCTAssertEqual(groups.last?.options.map(\.displayName), ["Low", "High"])
            XCTAssertEqual(groups.first { $0.baseModelRaw == "opus" }?.displayName, "Opus Latest (5.6)")
            XCTAssertEqual(AIModel.claudeCodeOpus.displayName, "Claude Code Opus Latest (5.6)")
        }
    }

    func testSavedModelSurvivesAMissingOrReducedList() throws {
        let defaultRaw = AgentModelCatalog.defaultModelRaw(for: .claudeCode, availability: availability)
        // What a relaunch restores for a saved agent model, Context Builder model, and Oracle model.
        func restored(_ raw: String) -> [String?] {
            [
                AgentModelCatalog.normalizePersistedSelection(agentRaw: "claudeCode", modelRaw: raw, availability: availability).modelRaw,
                AutoRecommendationEngine.resolveContextBuilderSelection(
                    persistedAgentRaw: "claudeCode",
                    persistedModelRaw: raw,
                    availability: availability
                )?.modelRaw,
                AIModel.fromModelName("claude_code__\(raw)")?.rawValue
            ]
        }

        // No list, as on a new profile or after the saved list is lost.
        try withStore(nil) {
            for raw in ["claude-opus-9-9", "claude-opus-9-9:high", "claude-opus-9-9:xhigh"] {
                XCTAssertEqual(restored(raw), [raw, raw, "claude_code__\(raw)"])
            }
            XCTAssertEqual(
                AgentModelCatalog.displayName(for: "claude-opus-9-9:high", agentKind: .claudeCode, availability: availability),
                "Opus 9.9 High"
            )
            XCTAssertEqual(AIModel.claudeCodeModel(specifier: "claude-opus-9-9").displayName, "Claude Code Opus 9.9")
            for malformed in ["claude-opus", "claude-opus-9-9:turbo", "gpt-9"] {
                XCTAssertEqual(restored(malformed)[0], defaultRaw, malformed)
            }
        }

        // A newer list that offers the saved model with fewer efforts, or with none.
        try withStore(Self.discoveryJSON) {
            for raw in ["claude-opus-9-1:xhigh", "claude-fable-9-2:high"] {
                XCTAssertEqual(restored(raw), [raw, raw, "claude_code__\(raw)"])
            }
        }
    }

    func testExplicitMCPRequestNeedsAListedModelAndEffort() throws {
        func resolve(_ modelID: String) throws -> String? {
            try AgentMCPSelectionResolver.resolve(modelID: modelID, availability: availability).modelRaw
        }

        try withStore(nil) {
            XCTAssertThrowsError(try resolve("claudeCode:claude-opus-9-1:high"), "Nothing is listed yet")
        }
        try withStore(Self.discoveryJSON) {
            XCTAssertEqual(try resolve("claudeCode:claude-opus-9-1:high"), "claude-opus-9-1:high")
            XCTAssertEqual(try resolve("claudeCode:claude-fable-9-2"), "claude-fable-9-2")
            for refused in [
                "claudeCode:claude-opus-9-1:xhigh",
                "claudeCode:claude-fable-9-2:high",
                "claudeCode:claude-opus-9-9",
                "claudeCode:claude-opus-9-9:high"
            ] {
                XCTAssertThrowsError(try resolve(refused), refused)
            }

            // A stored role pin stays usable after the list stops offering its model.
            AgentMCPSelectionResolver.testRoleDefaultsStore = AgentModelsProfileRoleDefaultsStore(
                overrides: [AgentModelCatalog.TaskLabelKind.engineer.rawValue: "claudeCode:claude-opus-9-9:high"]
            )
            defer { AgentMCPSelectionResolver.testRoleDefaultsStore = nil }
            XCTAssertEqual(try resolve("engineer"), "claude-opus-9-9:high")
        }
    }
}
