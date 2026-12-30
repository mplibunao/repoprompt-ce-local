import Combine
import Foundation
@testable import RepoPromptApp
import XCTest

/// Every store here reads and writes its own `UserDefaults` suite, never the user's saved list.
@MainActor
final class ClaudeDiscoveredModelTests: XCTestCase {
    /// The five aliases from Claude Code 2.1.358, with a made-up Haiku version outside the catalog.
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
      {"value": "haiku", "resolvedModel": "claude-haiku-9-9", "displayName": "Haiku", "description": "Haiku 9.9",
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

    /// A report on one line that lists only Opus 9.1, with `efforts`.
    private static func opus91Report(_ efforts: [String]) -> String {
        "[{\"value\": \"claude-opus-9-1\", \"supportedEffortLevels\": [\(efforts.map { "\"\($0)\"" }.joined(separator: ", "))]}]"
    }

    /// An empty folder that the test removes when it ends.
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeDiscoveredModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "ClaudeDiscoveredModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    /// A store on its own defaults, holding `json` when one is given.
    private func makeStore(_ json: String?) throws -> ClaudeDiscoveredModelStore {
        let store = try ClaudeDiscoveredModelStore(defaults: makeDefaults())
        if let json {
            store.accept(modelsJSON: json, reportedAt: .now)
            XCTAssertNotEqual(store.models, ClaudeDiscoveredModels(), "The fixture must report a model or an alias")
        }
        return store
    }

    /// Runs `body` with its own store bound as the current one, holding `json` when one is given.
    private func withStore<T>(_ json: String?, _ body: () throws -> T) throws -> T {
        try ClaudeDiscoveredModelStore.$current.withValue(makeStore(json), operation: body)
    }

    /// `preferences`, when given, holds the effort preferences the composer reads and writes.
    private func makeAgentModeViewModel(preferences: UserDefaults? = nil) -> AgentModeViewModel {
        AgentModeViewModel(
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("No Codex session starts in these tests")
            },
            testProviderPreferencesDefaults: preferences
        )
    }

    func testAliasOnlyReportAddsOnlyUnshippedModels() throws {
        let models = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: Self.aliasOnlyJSON))
        XCTAssertEqual(models.entries, [
            .init(id: "claude-haiku-9-9", displayName: "Haiku 9.9", description: "Haiku 9.9", efforts: [.low, .medium, .high, .xhigh, .max])
        ])
        XCTAssertEqual(models.aliasVersions, ["opus": "5.6", "fable": "5.2", "sonnet": "5.6", "haiku": "9.9"])
        XCTAssertEqual(models.displayName(forBaseModelRaw: "opus"), "Opus Latest (5.6)")
        XCTAssertNil(models.displayName(forBaseModelRaw: "opus[1m]"), "No opus[1m] row was reported")

        let crossFamily = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: #"[{"value": "opus", "resolvedModel": "claude-sonnet-5-5"}]"#))
        XCTAssertEqual(crossFamily, ClaudeDiscoveredModels(), "An alias that resolves to another family gets no version")

        let datedCopy = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: #"[{"value": "claude-opus-5-6-20261201"}]"#))
        XCTAssertEqual(datedCopy.entries, [], "A dated copy of a built-in model adds no second row")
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
        let reopened = ClaudeDiscoveredModelStore(defaults: defaults)
        XCTAssertEqual(reopened.models.entries.map(\.displayName), expected.entries.map(\.displayName))
        try ClaudeDiscoveredModelStore.$current.withValue(reopened) {
            let selection = try AgentMCPSelectionResolver.resolve(modelID: "claudeCode:claude-opus-9-0:low", availability: availability)
            XCTAssertEqual(selection.modelRaw, "claude-opus-9-0:low", "The previous process only offered High")
        }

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
        XCTAssertEqual(ClaudeDiscoveredModelStore(defaults: defaults).models.entries.map(\.id), ["claude-opus-9-1"])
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
            // The last two are a built-in model with `[1m]` and with a date, which the app doesn't
            // ship in exactly that form.
            for raw in ["claude-opus-9-9", "claude-opus-9-9:high", "claude-opus-9-9:xhigh", "claude-opus-5-6[1m]", "claude-haiku-4-5-20251001"] {
                XCTAssertEqual(restored(raw), [raw, raw, "claude_code__\(raw)"], raw)
            }
            XCTAssertEqual(
                AgentModelCatalog.displayName(for: "claude-opus-9-9:high", agentKind: .claudeCode, availability: availability),
                "Opus 9.9 High"
            )
            XCTAssertEqual(
                AgentModelCatalog.displayName(for: "claude-opus-5-6[1m]", agentKind: .claudeCode, availability: availability),
                "Opus 5.6 (1M)"
            )
            XCTAssertEqual(AIModel.claudeCodeModel(specifier: "claude-opus-9-9").displayName, "Claude Code Opus 9.9")
            // The Oracle's own dated model keeps its name and only the efforts its definition lists.
            XCTAssertEqual(AIModel.claudeCodeModel(specifier: "claude-haiku-4-5-20251001").displayName, "Claude Code Haiku 4.5")
            XCTAssertNil(AIModel.fromModelName("claude_code__claude-haiku-4-5-20251001:high"))
            for malformed in ["claude-opus", "claude-opus-9-9:turbo", "gpt-9"] {
                XCTAssertEqual(restored(malformed)[0], defaultRaw, malformed)
            }
            XCTAssertEqual(restored("claude-sonnet-4-5:xhigh")[0], "claude-sonnet-4-5", "Only the effort goes")
        }

        try withStore(Self.olderAliasesJSON) {
            for raw in ["sonnet:xhigh", "haiku:high"] {
                XCTAssertEqual(restored(raw), [raw, raw, "claude_code__\(raw)"])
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
                "claudeCode:claude-opus-9-9:high",
                "claudeCode:claude-opus-5-6[1m]",
                "claudeCode:claude-haiku-4-5-20251001"
            ] {
                XCTAssertThrowsError(try resolve(refused), refused)
            }

            // A second effort suffix would reach Claude Code inside the model name.
            XCTAssertEqual(try resolve("claudeCode:claude-sonnet-5-6:low"), "claude-sonnet-5-6:low")
            XCTAssertThrowsError(try resolve("claudeCode:claude-sonnet-5-6:high:low"))

            // A stored role pin stays usable after the list stops offering its model.
            AgentMCPSelectionResolver.testRoleDefaultsStore = AgentModelsProfileRoleDefaultsStore(
                overrides: [AgentModelCatalog.TaskLabelKind.engineer.rawValue: "claudeCode:claude-opus-9-9:high"]
            )
            defer { AgentMCPSelectionResolver.testRoleDefaultsStore = nil }
            XCTAssertEqual(try resolve("engineer"), "claude-opus-9-9:high")
        }
    }

    func testLaunchSendsOnlyListedEfforts() async throws {
        // In `discoveryJSON`, Opus 9.1 lists low and high, and Fable 9.2 lists none.
        let cases: [(raw: String, model: String, sent: ClaudeCodeEffortLevel?)] = [
            ("claude-opus-9-1:high", "claude-opus-9-1", .high),
            ("claude-opus-9-1:xhigh", "claude-opus-9-1", nil),
            ("claude-fable-9-2:high", "claude-fable-9-2", nil)
        ]
        try await ClaudeDiscoveredModelStore.$current.withValue(makeStore(Self.discoveryJSON)) {
            let controller = ClaudeNativeProcessSessionController(
                runID: UUID(),
                tabID: UUID(),
                windowID: 1,
                workspacePath: nil,
                config: .discovery(commandName: "/usr/bin/false"),
                environmentResolver: ClaudeCodeLaunchEnvironmentResolver(zaiKeyProvider: { nil })
            )
            func agentModeSettings(_ model: String, _ effort: ClaudeCodeEffortLevel? = nil) async throws -> [String: String]? {
                let request = try await controller.test_resolveApplyFlagSettingsRequest(model: model, effortLevel: effort)
                return request?["settings"] as? [String: String]
            }

            // Dropping an effort keeps the model it came with.
            for (raw, model, sent) in cases {
                let config = ClaudeCodeAgentConfig.discovery(modelString: raw)
                XCTAssertEqual(config.modelString, model, "Context Builder, \(raw)")
                XCTAssertEqual(config.effortLevel, sent, "Context Builder, \(raw)")
                XCTAssertEqual(
                    try ClaudeCodeProvider.resolveCLIModelSelection(for: .claudeCodeModel(specifier: raw)),
                    ClaudeCodeCLIModelSelection(modelArgument: model, effortLevel: sent),
                    "Oracle, \(raw)"
                )
                let agentModeSent = try await agentModeSettings(raw)
                XCTAssertEqual(
                    agentModeSent,
                    sent.map { ["model": model, "effortLevel": $0.rawValue] } ?? ["model": model],
                    "Agent Mode, \(raw)"
                )
            }
            // A live change supplies the effort apart from the model.
            let suppliedSent = try await agentModeSettings("claude-fable-9-2", .high)
            XCTAssertEqual(suppliedSent, ["model": "claude-fable-9-2"])

            ClaudeDiscoveredModelStore.current.accept(modelsJSON: Self.olderAliasesJSON, reportedAt: .now)
            let sonnet = try await agentModeSettings("sonnet:xhigh")
            let haiku = try await agentModeSettings("haiku:high")
            XCTAssertEqual(sonnet, ["model": "sonnet"])
            XCTAssertEqual(haiku, ["model": "haiku"])
        }
    }

    func testSonnetUsesTheCLIDefaultWhenTheListDropsItsStoredEffort() async throws {
        let preferences = try makeDefaults()
        ClaudeAgentToolPreferences.setEffortLevel(.xhigh, forModelRaw: "sonnet", agentKind: .claudeCode, defaults: preferences)
        try await ClaudeDiscoveredModelStore.$current.withValue(makeStore(Self.olderAliasesJSON)) {
            let agentMode = makeAgentModeViewModel(preferences: preferences)
            defer { agentMode.test_setCurrentTabIDOverride(nil) }
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.hasLoadedPersistedState = true
            session.selectedAgent = .claudeCode
            session.selectedModelRaw = "sonnet"
            agentMode.test_installLiveSession(session)
            agentMode.test_setCurrentTabIDOverride(session.tabID)
            agentMode.applySessionToBindings(session)

            let props = agentMode.ui.composer.props
            XCTAssertNil(props.selectedClaudeEffort, "The composer should show Default")
            let supplied = try XCTUnwrap(props.providerControls?.claudeTools?.effortLevel)
            let claude = try ScriptedClaude(folder: makeFolder(), models: Self.olderAliasesJSON.replacingOccurrences(of: "\n", with: ""))
            let controller = claude.makeController(preferences: preferences)
            try await claude.start(controller, model: session.selectedModelRaw, effortLevel: supplied)
            await controller.shutdown()
            XCTAssertEqual(try claude.flagSettingsAndMessages(), [.flagSettings(["model": "sonnet"])])
        }
    }

    func testInitialFlagsFollowTheListTheProcessReports() async throws {
        // Low is stored for Opus 9.1, which the saved list rules out by offering only High. The
        // process then reports Low and Medium, so the stored Low applies again.
        let preferences = try makeDefaults()
        ClaudeAgentToolPreferences.setEffortLevel(.low, forModelRaw: "claude-opus-9-1", agentKind: .claudeCode, defaults: preferences)
        let cases: [(raw: String, sent: [String: AnyHashable])] = [
            ("claude-opus-9-1", ["model": "claude-opus-9-1", "effortLevel": "low"]),
            ("claude-opus-9-1:high", ["model": "claude-opus-9-1"])
        ]
        for (raw, sent) in cases {
            try await ClaudeDiscoveredModelStore.$current.withValue(makeStore(Self.opus91Report(["high"]))) {
                // The coordinator reads the effort before the process starts.
                let supplied = ClaudeAgentToolPreferences.effortLevel(forModelRaw: raw, agentKind: .claudeCode, defaults: preferences)
                XCTAssertEqual(supplied, .high, raw)
                let claude = try ScriptedClaude(folder: makeFolder(), models: Self.opus91Report(["low", "medium"]))
                let controller = claude.makeController(preferences: preferences)
                try await claude.start(controller, model: raw, effortLevel: supplied)
                await controller.shutdown()
                XCTAssertEqual(try claude.flagSettingsAndMessages(), [.flagSettings(sent)], raw)
            }
        }
    }

    func testTurnOnARunningProcessSendsOnlyWhatANewerListChanges() async throws {
        // Nothing is stored, so the composer shows High while Opus 9.1 lists it, and Medium after a
        // list drops High.
        let preferences = try makeDefaults()
        let store = try makeStore(nil)
        try await ClaudeDiscoveredModelStore.$current.withValue(store) {
            let model = "claude-opus-9-1"
            let composerEffort = { ClaudeAgentToolPreferences.effortLevel(forModelRaw: model, agentKind: .claudeCode, defaults: preferences) }
            let claude = try ScriptedClaude(folder: makeFolder(), models: Self.opus91Report(["low", "high"]))
            let controller = claude.makeController(preferences: preferences)
            try await claude.start(controller, model: model, effortLevel: composerEffort())

            let firstTurnSent = try await controller.reconcileModelAndEffort(model: model, effortLevel: composerEffort())
            XCTAssertFalse(firstTurnSent, "The process already holds High")
            _ = try await controller.sendUserMessage("first")

            // Another session reports a list without High.
            store.accept(modelsJSON: Self.opus91Report(["low", "medium"]), reportedAt: .now)
            let secondTurnSent = try await controller.reconcileModelAndEffort(model: model, effortLevel: composerEffort())
            XCTAssertTrue(secondTurnSent)
            _ = try await controller.sendUserMessage("second")

            try await startupTestEventually {
                (try? claude.flagSettingsAndMessages().filter { $0 == .userMessage }.count) == 2
            }
            await controller.shutdown()
            XCTAssertEqual(try claude.flagSettingsAndMessages(), [
                .flagSettings(["model": model, "effortLevel": "high"]),
                .userMessage,
                .flagSettings(["model": model, "effortLevel": "medium"]),
                .userMessage
            ])
        }
    }

    func testRunningProcessGivesUpAnEffortItsModelNoLongerLists() async throws {
        // Claude Code keeps the effort it was last sent until a request sets it to null.
        let store = try makeStore(nil)
        try await ClaudeDiscoveredModelStore.$current.withValue(store) {
            let model = "claude-opus-9-1"
            let claude = try ScriptedClaude(folder: makeFolder(), models: Self.opus91Report(["low", "high"]))
            let controller = try claude.makeController(preferences: makeDefaults())
            func reconcile() async throws -> Bool {
                try await controller.reconcileModelAndEffort(model: "\(model):low", effortLevel: .low)
            }
            try await claude.start(controller, model: "\(model):low", effortLevel: .low)

            // Another session reports a list without Low, and the process refuses the first clear.
            store.accept(modelsJSON: Self.opus91Report(["medium"]), reportedAt: .now)
            try claude.setRefusesFlagSettings(true)
            do {
                _ = try await reconcile()
                XCTFail("The refused request must throw")
            } catch {}
            try claude.setRefusesFlagSettings(false)
            let retried = try await reconcile()
            let repeated = try await reconcile()
            // Changing another chat's effort sends this one a live update.
            try await controller.applyModelAndEffort(model: "\(model):low", effortLevel: .low)
            store.accept(modelsJSON: Self.opus91Report([]), reportedAt: .now)
            let repeatedWithoutEfforts = try await reconcile()
            store.accept(modelsJSON: Self.opus91Report(["low", "medium"]), reportedAt: .now)
            let restored = try await reconcile()
            await controller.shutdown()

            XCTAssertTrue(retried)
            XCTAssertFalse(repeated, "The process already gave up the effort")
            XCTAssertFalse(repeatedWithoutEfforts, "The process already gave up the effort")
            XCTAssertTrue(restored)
            XCTAssertEqual(try claude.flagSettingsAndMessages(), [
                .flagSettings(["model": model, "effortLevel": "low"]),
                .flagSettings(["model": model, "effortLevel": NSNull()]),
                .flagSettings(["model": model, "effortLevel": NSNull()]),
                .flagSettings(["model": model, "effortLevel": "low"])
            ])
        }
    }

    func testStartingProcessIsToldOnlyOnceToGiveUpAnEffort() async throws {
        let store = try makeStore(nil)
        try await ClaudeDiscoveredModelStore.$current.withValue(store) {
            let model = "claude-opus-9-1"
            let claude = try ScriptedClaude(folder: makeFolder(), models: Self.opus91Report(["low", "high"]))
            let controller = try claude.makeController(preferences: makeDefaults())
            func waitForRequests(_ count: Int) async throws {
                try await startupTestEventually { (try? claude.flagSettingsAndMessages().count) == count }
            }
            // Changing another chat's effort sends this one a live update, which waits while it starts.
            func changeAnotherChatsEffort() async throws {
                try await controller.applyModelAndEffort(model: "\(model):low", effortLevel: .low)
            }
            // A third request would be a second clear. It gets its answer, so it fails the comparison
            // below instead of stalling the start.
            try claude.holdFlagSettingsReplies()
            try claude.answerFlagSettings(3)
            let start = Task { try await claude.start(controller, model: "\(model):low", effortLevel: .low) }
            try await waitForRequests(1)

            store.accept(modelsJSON: Self.opus91Report([]), reportedAt: .now)
            try await changeAnotherChatsEffort()
            try claude.answerFlagSettings(1)
            try await waitForRequests(2)
            try await changeAnotherChatsEffort()
            try claude.answerFlagSettings(2)
            try await start.value
            _ = try await controller.sendUserMessage("first")
            try await startupTestEventually { (try? claude.flagSettingsAndMessages().last) == .userMessage }
            await controller.shutdown()

            XCTAssertEqual(try claude.flagSettingsAndMessages(), [
                .flagSettings(["model": model, "effortLevel": "low"]),
                .flagSettings(["model": model, "effortLevel": NSNull()]),
                .userMessage
            ])
        }
    }

    func testChangedListRefreshesOracleListAndAliasLabels() async throws {
        let store = try makeStore(nil)
        await ClaudeDiscoveredModelStore.$current.withValue(store) {
            // Both view models subscribe to the store bound while they are created.
            let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let settings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            defer { settings.prepareForWindowClose() }
            settings.isClaudeCodeConnected = true
            await settings.updateAvailableModels()
            let agentMode = makeAgentModeViewModel()
            agentMode.selectedModelRaw = "opus"
            XCTAssertEqual(agentMode.ui.composer.props.selectedModelDisplayName, "Opus Latest")

            // The Oracle list is rebuilt one hop after the store sends.
            @MainActor
            func awaitPublication(where isExpected: @escaping ([AIModel]) -> Bool, after change: () -> Void) async {
                let published = expectation(description: "The Oracle list is published again")
                published.assertForOverFulfill = false
                let subscription = settings.$availableModels.dropFirst().filter(isExpected).sink { _ in published.fulfill() }
                change()
                await fulfillment(of: [published], timeout: 5)
                subscription.cancel()
            }

            let discovered = "claude_code__claude-opus-9-1:high"
            let start = ContinuousClock.now
            await awaitPublication(where: { $0.contains { $0.rawValue == discovered } }) {
                store.accept(modelsJSON: Self.discoveryJSON, reportedAt: start)
            }
            XCTAssertEqual(AIModel.claudeCodeOpus.displayName, "Claude Code Opus Latest (5.6)")
            XCTAssertEqual(agentMode.ui.composer.props.selectedModelDisplayName, "Opus Latest (5.6)")

            // Only the alias version changes, so every model keeps its identity, and the list must
            // still be published for the views to read the new labels.
            let identities = settings.availableModels
            let olderOpus = Self.discoveryJSON.replacingOccurrences(of: "claude-opus-5-6", with: "claude-opus-5-5")
            await awaitPublication(where: { _ in true }) {
                store.accept(modelsJSON: olderOpus, reportedAt: start.advanced(by: .seconds(1)))
            }
            XCTAssertEqual(settings.availableModels, identities)
            XCTAssertEqual(AIModel.claudeCodeOpus.displayName, "Claude Code Opus Latest (5.5)")
            XCTAssertEqual(agentMode.ui.composer.props.selectedModelDisplayName, "Opus Latest (5.5)")

            // Only the selected model's efforts change, so its name stays the same. The shown effort
            // comes from the provider controls, which exist only for an active session. Each list
            // offers one effort, so an effort preference stored on this machine can't change the result.
            let listed = { (effort: String) in olderOpus.replacingOccurrences(of: #"["low", "high"]"#, with: "[\"\(effort)\"]") }
            store.accept(modelsJSON: listed("high"), reportedAt: start.advanced(by: .seconds(2)))
            let tabID = UUID()
            agentMode.test_setCurrentTabIDOverride(tabID)
            defer { agentMode.test_setCurrentTabIDOverride(nil) }
            let session = AgentModeViewModel.TabSession(tabID: tabID)
            session.hasLoadedPersistedState = true
            session.selectedModelRaw = "claude-opus-9-1"
            agentMode.test_installLiveSession(session)
            agentMode.applySessionToBindings(session)
            XCTAssertEqual(agentMode.ui.composer.props.claudeEfforts, [.high])
            XCTAssertEqual(agentMode.ui.composer.props.providerControls?.claudeTools?.effortLevel, .high)
            store.accept(modelsJSON: listed("low"), reportedAt: start.advanced(by: .seconds(3)))
            XCTAssertEqual(agentMode.ui.composer.props.selectedModelDisplayName, "Opus 9.1")
            XCTAssertEqual(agentMode.ui.composer.props.claudeEfforts, [.low])
            XCTAssertEqual(agentMode.ui.composer.props.providerControls?.claudeTools?.effortLevel, .low)
        }
    }

    func testComposerEffortChoiceReplacesAnEncodedEffort() async throws {
        // A handoff leaves the destination tab on an encoded ID, and a later list gives its model
        // only Low and Medium.
        let encoded = "claude-opus-9-1:high"
        let lowAndMedium = #"[{"value": "claude-opus-9-1", "supportedEffortLevels": ["low", "medium"]}]"#
        let store = try makeStore(nil)
        try await ClaudeDiscoveredModelStore.$current.withValue(store) {
            let agentMode = try makeAgentModeViewModel(preferences: makeDefaults())
            defer { agentMode.test_setCurrentTabIDOverride(nil) }
            @MainActor
            func activate(_ modelRaw: String) -> AgentModeViewModel.TabSession {
                let session = AgentModeViewModel.TabSession(tabID: UUID())
                session.hasLoadedPersistedState = true
                session.selectedAgent = .claudeCode
                session.selectedModelRaw = modelRaw
                agentMode.test_installLiveSession(session)
                agentMode.test_setCurrentTabIDOverride(session.tabID)
                agentMode.applySessionToBindings(session)
                return session
            }

            let session = activate(encoded)
            store.accept(modelsJSON: lowAndMedium, reportedAt: .now)
            XCTAssertEqual(session.selectedModelRaw, encoded, "A new list alone keeps the saved ID")

            agentMode.setClaudeEffortLevel(.low)
            XCTAssertEqual(session.selectedModelRaw, "claude-opus-9-1:low")
            XCTAssertEqual(agentMode.ui.composer.props.providerControls?.claudeTools?.effortLevel, .low)
            // What the coordinator hands the controller for the tab's first launch.
            let controller = ClaudeNativeProcessSessionController(
                runID: UUID(),
                tabID: session.tabID,
                windowID: 1,
                workspacePath: nil,
                config: .discovery(commandName: "/usr/bin/false"),
                environmentResolver: ClaudeCodeLaunchEnvironmentResolver(zaiKeyProvider: { nil })
            )
            let request = try await controller.test_resolveApplyFlagSettingsRequest(
                model: session.selectedModelRaw,
                effortLevel: agentMode.providerBindingService.claudeEffortLevel(
                    forModelRaw: session.selectedModelRaw,
                    agentKind: .claudeCode
                )
            )
            XCTAssertEqual(request?["settings"] as? [String: String], ["model": "claude-opus-9-1", "effortLevel": "low"])

            let controlled = activate(encoded)
            agentMode.test_setMCPControlledTabIDs([controlled.tabID])
            agentMode.setClaudeEffortLevel(.medium)
            XCTAssertEqual(controlled.selectedModelRaw, encoded, "An MCP-controlled tab keeps the ID it was given")
        }
    }

    func testEffortChoiceKeepsTheModelWhileClaudeIsDisconnected() throws {
        let agentMode = try makeAgentModeViewModel(preferences: makeDefaults())
        agentMode.test_agentAvailabilityContextOverride = AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: false,
            codexAvailable: true,
            openCodeAvailable: false
        )
        var lastUsedClaudeModels: [String] = []
        agentMode.test_lastUsedModelObserver = { agent, modelRaw in
            if agent == .claudeCode {
                lastUsedClaudeModels.append(modelRaw)
            }
        }
        defer { agentMode.test_setCurrentTabIDOverride(nil) }
        // An open tab keeps its model after Claude Code disconnects.
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.hasLoadedPersistedState = true
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-sonnet-5-6:high"
        agentMode.test_installLiveSession(session)
        agentMode.test_setCurrentTabIDOverride(session.tabID)
        agentMode.applySessionToBindings(session)
        XCTAssertEqual(agentMode.selectedModelRaw, "claude-sonnet-5-6:high")

        agentMode.setClaudeEffortLevel(.low)
        XCTAssertEqual(session.selectedModelRaw, "claude-sonnet-5-6:low")
        XCTAssertEqual(lastUsedClaudeModels, ["claude-sonnet-5-6:low"])
    }

    func testOnlyNativeClaudeSessionsFeedTheStore() throws {
        let response: [String: Any] = try [
            "models": JSONSerialization.jsonObject(with: Data(Self.discoveryJSON.utf8)),
            "pid": 42
        ]
        for variant in [ClaudeCodeRuntimeVariant.glm, .kimi, .customCompatible] {
            let snapshot = ClaudeNativeProcessSessionController.parseInitializeResponseSnapshot(from: response, variant: variant)
            XCTAssertNil(snapshot.modelsJSON, variant.rawValue)
            XCTAssertNil(snapshot.modelsReportedAt, variant.rawValue)
            XCTAssertEqual(snapshot.pid, 42, "Only the model list is withheld")
        }

        // A native report reaching a session whose agent is a compatible backend still adds nothing.
        let native = ClaudeNativeProcessSessionController.parseInitializeResponseSnapshot(from: response)
        let status = NativeAgentRuntimeRuntimeInitStatus(sessionID: nil, tools: [], mcpServerStatuses: [:], initializeResponse: native)
        try withStore(nil) {
            let viewModel = makeAgentModeViewModel()
            let coordinator = viewModel.claudeCoordinator
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            for agent in [AgentProviderKind.claudeCodeGLM, .kimiCode, .customClaudeCompatible] {
                session.selectedAgent = agent
                coordinator.observeRuntimeInit(status, session: session)
                XCTAssertEqual(ClaudeDiscoveredModelStore.current.models, ClaudeDiscoveredModels(), agent.rawValue)
            }
            session.selectedAgent = .claudeCode
            coordinator.observeRuntimeInit(status, session: session)
            XCTAssertEqual(ClaudeDiscoveredModelStore.current.models.entries.map(\.id), ["claude-opus-9-1", "claude-fable-9-2"])
        }
    }

    private static let olderAliasesJSON = """
    [
      {"value": "opus", "resolvedModel": "claude-opus-4-6"},
      {"value": "sonnet", "resolvedModel": "claude-sonnet-4-6", "supportedEffortLevels": ["low", "medium", "high"]},
      {"value": "haiku", "resolvedModel": "claude-haiku-4-5", "supportsEffort": false}
    ]
    """

    private func discoveryWindow(_ alias: String) throws -> Int? {
        let claude = try XCTUnwrap(AgentModelCatalog.discoveryAgents(availability: availability).first { $0.agent == .claudeCode })
        let model = try XCTUnwrap(claude.models.first { $0.id == alias })
        XCTAssertEqual(try XCTUnwrap(model.startTargets.first).contextWindowTokens, model.contextWindowTokens, alias)
        return model.contextWindowTokens
    }

    func testReopenedCatalogPublishesOnlyTheFirstUnchangedReport() throws {
        // A built-in model without an alias adds nothing to the catalog, even after confirmation.
        let report = #"[{"value":"claude-sonnet-4-6"}]"#
        let defaults = try makeDefaults()
        defaults.set(report, forKey: storageKey)
        let reopened = ClaudeDiscoveredModelStore(defaults: defaults)
        let cached = reopened.models
        var updates = 0
        let subscription = reopened.changes.sink { updates += 1 }
        defer { subscription.cancel() }

        let start = ContinuousClock.now
        reopened.accept(modelsJSON: report, reportedAt: start)
        XCTAssertEqual(reopened.models, cached)
        XCTAssertEqual(updates, 1, "The first report confirms the cached list")
        reopened.accept(modelsJSON: report, reportedAt: start.advanced(by: .seconds(1)))
        XCTAssertEqual(updates, 1, "Later identical reports need no refresh")
    }

    func testReopenedCatalogUsesCachedNamesUntilTheFirstClaudeReport() throws {
        for (report, window, offersXHigh) in [(Self.aliasOnlyJSON, 1_000_000, true), (Self.olderAliasesJSON, 200_000, false)] {
            let defaults = try makeDefaults()
            ClaudeDiscoveredModelStore(defaults: defaults).accept(modelsJSON: Self.olderAliasesJSON, reportedAt: .now)
            let reopened = ClaudeDiscoveredModelStore(defaults: defaults)
            try ClaudeDiscoveredModelStore.$current.withValue(reopened) {
                @MainActor
                func request() throws -> String? {
                    try AgentMCPSelectionResolver.resolve(modelID: "claudeCode:sonnet:xhigh", availability: availability).modelRaw
                }
                XCTAssertEqual(reopened.models.displayName(forBaseModelRaw: "sonnet"), "Sonnet Latest (4.6)")
                XCTAssertNil(try discoveryWindow("sonnet"))
                XCTAssertEqual(try request(), "sonnet:xhigh", "A cached effort list must not block the first launch")

                reopened.accept(modelsJSON: report, reportedAt: .now)
                XCTAssertEqual(try discoveryWindow("sonnet"), window)
                if offersXHigh {
                    XCTAssertEqual(try request(), "sonnet:xhigh")
                } else {
                    XCTAssertThrowsError(try request())
                }
            }
        }
    }

    func testHandoffKeepsTheClaudeModelWhenItsEffortDisappears() throws {
        try withStore(Self.olderAliasesJSON) {
            let options = AgentModelCatalog.options(for: .claudeCode, availability: availability)
            let config = AgentHandoffConfig(
                itemID: UUID(),
                defaultDestinationAgent: .claudeCode,
                defaultModelRaw: "opus:high",
                defaultReasoningEffortRaw: nil,
                availableAgentsProvider: { [.claudeCode] },
                modelOptionsProvider: { _ in options },
                windowID: 1,
                buildPayloadForClipboard: { "" },
                performHandoff: { _ in }
            )
            XCTAssertEqual(AgentHandoffPopover.initialModelRaw(for: .claudeCode, preferredModelRaw: "sonnet:low", config: config), "sonnet:low")
            for (raw, base) in [("haiku:high", "haiku"), ("sonnet:xhigh", "sonnet")] {
                let initial = AgentHandoffPopover.initialModelRaw(for: .claudeCode, preferredModelRaw: raw, config: config)
                XCTAssertEqual(initial, base, "Opening a handoff from \(raw)")
                let reconciled = AgentHandoffPopover.initialModelRaw(
                    for: .claudeCode,
                    preferredModelRaw: config.defaultModelRaw,
                    config: config,
                    currentModelRaw: raw
                )
                XCTAssertEqual(reconciled, base, "Refreshing a handoff after choosing \(raw)")
            }
        }
    }

    func testAliasContextWindowsFollowReportedTargetAndStayUnknownOtherwise() throws {
        func indicatorWindow(_ modelRaw: String, usage: AgentContextUsage? = nil) -> Int? {
            let store = AgentRuntimeMetricsUIStore()
            store.update(
                transcriptSnapshot: AgentTranscriptAnalyticsSnapshot(),
                codexUsage: usage,
                liveSelectedFileCount: nil,
                selectedAgent: .claudeCode,
                selectedModelRaw: modelRaw
            )
            return store.runtimeVM.snapshot.effectiveContextWindowTokens
        }

        try withStore(nil) {
            for alias in ["opus", "sonnet", "haiku"] {
                XCTAssertNil(indicatorWindow(alias), "Before initialize: \(alias)")
                XCTAssertNil(indicatorWindow("\(alias):high"), "Before initialize encoded: \(alias)")
                XCTAssertNil(try discoveryWindow(alias), "Discovery before initialize: \(alias)")
            }
            XCTAssertEqual(indicatorWindow("opus[1m]"), 1_000_000)
            XCTAssertEqual(indicatorWindow("claude-sonnet-4-6"), 200_000)
        }

        try withStore(Self.aliasOnlyJSON) {
            XCTAssertEqual(indicatorWindow("opus"), 1_000_000)
            XCTAssertEqual(indicatorWindow("sonnet:high"), 1_000_000)
            XCTAssertNil(indicatorWindow("haiku"), "Haiku 9.9 is unshipped and reports no window in initialize")
            XCTAssertEqual(try discoveryWindow("opus"), 1_000_000)
            XCTAssertEqual(try discoveryWindow("sonnet"), 1_000_000)
            XCTAssertNil(try discoveryWindow("haiku"))
            let liveUsage = AgentContextUsage(modelContextWindow: 250_000, lastTotalTokens: 150_000, totalTotalTokens: 150_000)
            XCTAssertEqual(indicatorWindow("sonnet", usage: liveUsage), 250_000)
            XCTAssertEqual(indicatorWindow("haiku", usage: liveUsage), 250_000)
            let cappedSession = AgentModeViewModel.TabSession(tabID: UUID())
            cappedSession.selectedAgent = .claudeCode
            cappedSession.selectedModelRaw = "sonnet"
            cappedSession.claudeAutoCompactWindowTokens = 400_000
            XCTAssertEqual(ClaudeContextUsageEstimator.resolvedContextWindow(reported: nil, session: cappedSession), 400_000)
        }

        try withStore(Self.olderAliasesJSON) {
            for alias in ["opus", "sonnet", "haiku"] {
                XCTAssertEqual(indicatorWindow(alias), 200_000, "Older CLI: \(alias)")
                XCTAssertEqual(try discoveryWindow(alias), 200_000, "Older CLI discovery: \(alias)")
            }
            XCTAssertEqual(indicatorWindow("opus[1m]"), 1_000_000)
        }
    }

    func testFirstInitializeRefreshesOpenIndicatorAndMenusWithoutChangingRunningChat() async throws {
        let store = try makeStore(nil)
        await ClaudeDiscoveredModelStore.$current.withValue(store) {
            let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let settings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            defer { settings.prepareForWindowClose() }
            settings.isClaudeCodeConnected = true
            await settings.updateAvailableModels()

            let agentMode = makeAgentModeViewModel()
            let idleTab = UUID()
            let runningTab = UUID()
            defer { agentMode.test_setCurrentTabIDOverride(nil) }

            let idleSession = AgentModeViewModel.TabSession(tabID: idleTab)
            idleSession.hasLoadedPersistedState = true
            idleSession.selectedAgent = .claudeCode
            idleSession.selectedModelRaw = "sonnet:xhigh"
            agentMode.test_installLiveSession(idleSession)

            let runningSession = AgentModeViewModel.TabSession(tabID: runningTab)
            runningSession.hasLoadedPersistedState = true
            runningSession.selectedAgent = .claudeCode
            runningSession.selectedModelRaw = "sonnet"
            runningSession.runState = .running
            runningSession.codexContextUsage = AgentContextUsage(
                modelContextWindow: 250_000,
                lastTotalTokens: 40000,
                totalTotalTokens: 40000
            )
            agentMode.test_installLiveSession(runningSession)

            agentMode.test_setCurrentTabIDOverride(idleTab)
            agentMode.applySessionToBindings(idleSession)
            let json = #"{"status":"ok","files":[{"path":"Test.swift","tokens":10,"render_mode":"full","is_auto":false}],"total_tokens":10}"#
            let tool = AgentChatItem(timestamp: .now, kind: .toolResult, text: json, toolName: "manage_selection", toolResultJSON: json)
            idleSession.transcriptAnalyticsSnapshot = AgentTranscriptAnalyticsSnapshot(latestManageSelectionItem: tool)
            let metrics = agentMode.ui.runtimeMetrics
            agentMode.syncRuntimeMetricsUIState()
            XCTAssertEqual(metrics.runtimeVM.snapshot.selectionTokens, 10)
            metrics.update(
                transcriptSnapshot: idleSession.transcriptAnalyticsSnapshot,
                codexUsage: nil,
                liveSelectedFileCount: 0,
                selectedAgent: .claudeCode,
                selectedModelRaw: idleSession.selectedModelRaw
            )
            XCTAssertNil(metrics.runtimeVM.snapshot.effectiveContextWindowTokens)
            let revisionBefore = metrics.revision

            let xhigh = AIModel.claudeCodeModel(specifier: "sonnet:xhigh")
            XCTAssertTrue(settings.availableModels.contains(xhigh))
            XCTAssertEqual(agentMode.ui.composer.props.selectedClaudeEffort, .xhigh)
            let published = expectation(description: "Oracle models refresh after first initialize")
            published.assertForOverFulfill = false
            let sub = settings.$availableModels.dropFirst().filter { !$0.contains(xhigh) }.sink { _ in published.fulfill() }
            let report = #"[{"value":"sonnet","resolvedModel":"claude-sonnet-5-6","supportedEffortLevels":["low","high"]}]"#
            store.accept(modelsJSON: report, reportedAt: .now)
            // The store calls its subscribers before `accept` returns, so the open chat is checked here. During the wait
            // below, another refresh of the chat can replace the file count that was set by hand.
            XCTAssertEqual(metrics.runtimeVM.snapshot.effectiveContextWindowTokens, 1_000_000)
            XCTAssertGreaterThan(metrics.revision, revisionBefore)
            XCTAssertEqual(metrics.runtimeVM.snapshot.selectionFileCount, 0)
            XCTAssertNil(metrics.runtimeVM.snapshot.selectionTokens)
            XCTAssertEqual(agentMode.ui.composer.props.selectedModelDisplayName, "Sonnet Latest (5.6)")
            XCTAssertEqual(agentMode.ui.composer.props.claudeEfforts, [.low, .high])
            XCTAssertNil(agentMode.ui.composer.props.selectedClaudeEffort, "The CLI gets its default effort")

            await fulfillment(of: [published], timeout: 5)
            sub.cancel()

            XCTAssertEqual(idleSession.selectedModelRaw, "sonnet:xhigh")
            XCTAssertEqual(runningSession.runState, .running)
            XCTAssertEqual(runningSession.selectedModelRaw, "sonnet")
            XCTAssertEqual(runningSession.codexContextUsage?.modelContextWindow, 250_000)
        }
    }

    func testAliasEffortsFollowReportedListAcrossAgentModeOracleMCPAndLaunch() throws {
        func agentMenuEfforts(_ alias: String) -> [String]? {
            let options = AgentModelCatalog.options(for: .claudeCode, availability: availability)
            let menu = AgentModelCatalog.claudeMenu(for: options, agentKind: .claudeCode)
            guard let group = menu.groups.first(where: { $0.baseModelRaw == alias }) else { return nil }
            return group.options.compactMap { ClaudeModelSpecifier(raw: $0.rawValue).effortLevel?.rawValue }
        }

        func oracleMenuEfforts(_ alias: String) -> [String]? {
            let menu = ClaudeCodeAIModelCatalog.menu(for: ClaudeCodeAIModelCatalog.modelsForPicker())
            guard let group = menu.groups.first(where: { $0.baseModelRaw == alias }) else { return nil }
            return group.options.compactMap { option in
                option.model.claudeCodeRuntimeSpecifierRaw.flatMap { ClaudeModelSpecifier(raw: $0).explicitEffortLevel?.rawValue }
            }
        }

        let allFive = ["low", "medium", "high", "xhigh", "max"]

        for json in [nil, Self.aliasOnlyJSON] {
            try withStore(json) {
                for alias in ["sonnet", "haiku"] {
                    XCTAssertEqual(agentMenuEfforts(alias), allFive, "Agent Mode \(alias)")
                    XCTAssertEqual(oracleMenuEfforts(alias), allFive, "Oracle \(alias)")
                    XCTAssertEqual(
                        try AgentMCPSelectionResolver.resolve(modelID: "claudeCode:\(alias):xhigh", availability: availability).modelRaw,
                        "\(alias):xhigh"
                    )
                }
                XCTAssertEqual(oracleMenuEfforts("sonnet[1m]"), allFive)
            }
        }

        try withStore(Self.olderAliasesJSON) {
            XCTAssertEqual(agentMenuEfforts("opus"), allFive, "An omitted list keeps the fallback")
            XCTAssertEqual(agentMenuEfforts("sonnet"), ["low", "medium", "high"])
            XCTAssertEqual(oracleMenuEfforts("sonnet"), ["low", "medium", "high"])
            XCTAssertEqual(oracleMenuEfforts("sonnet[1m]"), ["low", "medium", "high"])
            XCTAssertEqual(agentMenuEfforts("haiku"), [])
            XCTAssertEqual(oracleMenuEfforts("haiku"), [])

            XCTAssertEqual(
                try AgentMCPSelectionResolver.resolve(modelID: "claudeCode:sonnet:high", availability: availability).modelRaw,
                "sonnet:high"
            )
            XCTAssertEqual(
                try AgentMCPSelectionResolver.resolve(modelID: "claudeCode:haiku", availability: availability).modelRaw,
                "haiku"
            )
            XCTAssertThrowsError(try AgentMCPSelectionResolver.resolve(modelID: "claudeCode:sonnet:xhigh", availability: availability)) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains("effort 'xhigh'"), message)
                XCTAssertTrue(message.contains("low, medium, high"), message)
            }
            XCTAssertThrowsError(try AgentMCPSelectionResolver.resolve(modelID: "claudeCode:haiku:high", availability: availability))
            for (raw, base) in [("sonnet:xhigh", "sonnet"), ("haiku:high", "haiku")] {
                let config = ClaudeCodeAgentConfig.discovery(modelString: raw)
                XCTAssertEqual(config.modelString, base, raw)
                XCTAssertNil(config.effortLevel, raw)
                XCTAssertEqual(
                    try ClaudeCodeProvider.resolveCLIModelSelection(for: .claudeCodeModel(specifier: raw)),
                    ClaudeCodeCLIModelSelection(modelArgument: base, effortLevel: nil),
                    raw
                )
            }
        }
    }
}

/// A `claude` stand-in that records each line it receives, answers every control request, and
/// reports the models it was made with at `initialize`. It can refuse flag settings, and hold its
/// replies to them.
private struct ScriptedClaude {
    enum Received: Equatable {
        case flagSettings([String: AnyHashable])
        case userMessage
    }

    private static let script = #"""
    #!/bin/sh
    dir=$(/usr/bin/dirname "$0")
    settings=0
    while IFS= read -r line; do
      printf '%s\n' "$line" >> "$dir/received.jsonl"
      case "$line" in
        *'"type":"control_request"'*) ;;
        *) continue ;;
      esac
      id=$(printf '%s\n' "$line" | /usr/bin/sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
      body=''
      subtype=success
      case "$line" in
        *'"subtype":"initialize"'*) body=",\"response\":{\"models\":$(/bin/cat "$dir/models.json")}" ;;
        *'"subtype":"apply_flag_settings"'*)
          settings=$((settings + 1))
          while [ -e "$dir/hold" ] && [ ! -e "$dir/answer-$settings" ]; do /bin/sleep 0.02; done
          [ -e "$dir/refuse" ] && subtype=error && body=',"error":"refused"' ;;
      esac
      printf '{"type":"control_response","response":{"subtype":"%s","request_id":"%s"%s}}\n' "$subtype" "$id" "$body"
    done
    """#

    let folder: URL

    private var executable: URL {
        folder.appendingPathComponent("claude")
    }

    /// `models` must be on one line, because each answer is one line.
    init(folder: URL, models: String) throws {
        self.folder = folder
        try models.write(to: folder.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
        try Self.script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func setRefusesFlagSettings(_ refuses: Bool) throws {
        let marker = folder.appendingPathComponent("refuse")
        if refuses {
            try Data().write(to: marker)
        } else {
            try FileManager.default.removeItem(at: marker)
        }
    }

    /// Holds the reply to each flag settings request until `answerFlagSettings` is called with its
    /// number, counted from 1.
    func holdFlagSettingsReplies() throws {
        try Data().write(to: folder.appendingPathComponent("hold"))
    }

    func answerFlagSettings(_ number: Int) throws {
        try Data().write(to: folder.appendingPathComponent("answer-\(number)"))
    }

    /// A native controller that launches this stand-in without the app's MCP server, and reads
    /// effort preferences from `preferences`.
    func makeController(preferences: UserDefaults) -> ClaudeNativeProcessSessionController {
        ClaudeNativeProcessSessionController(
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: folder.path,
            config: .discovery(commandName: executable.path),
            environmentResolver: ClaudeCodeLaunchEnvironmentResolver(zaiKeyProvider: { nil }),
            configService: MCPConfigExportService(
                identity: .repoPromptCE(.debug),
                configDirectoryURL: folder.appendingPathComponent("MCP", isDirectory: true),
                renderServerConfig: { #"{"mcpServers":{}}"# }
            ),
            serverReadiness: { true },
            effortChoice: { modelRaw in
                ClaudeAgentToolPreferences.effortLevel(forModelRaw: modelRaw, agentKind: .claudeCode, defaults: preferences)
            }
        )
    }

    /// Starts `controller` on this stand-in. A start the stand-in never answers is shut down, which
    /// fails its pending request, so a broken script fails the test instead of stalling the run.
    func start(
        _ controller: ClaudeNativeProcessSessionController,
        model: String,
        effortLevel: ClaudeCodeEffortLevel
    ) async throws {
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            await controller.shutdown()
        }
        defer { watchdog.cancel() }
        _ = try await controller.startOrResume(existingSessionID: nil, model: model, effortLevel: effortLevel)
    }

    /// The `apply_flag_settings` requests and user messages received so far, in order.
    func flagSettingsAndMessages() throws -> [Received] {
        let url = folder.appendingPathComponent("received.jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { line in
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            if object?["type"] as? String == "user" {
                return .userMessage
            }
            guard let request = object?["request"] as? [String: Any],
                  request["subtype"] as? String == "apply_flag_settings"
            else {
                return nil
            }
            return .flagSettings(request["settings"] as? [String: AnyHashable] ?? [:])
        }
    }
}
