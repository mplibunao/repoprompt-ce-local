@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

final class CodexDiscoveredEffortTests: XCTestCase {
    func testAdvertisedAstraEffortsProduceStandardAndFastWireParameters() throws {
        let records = [record("gpt-6-astra", efforts: ["high", "max", "ultra"], defaultEffort: "high")]
        let options = CodexDynamicModelMapper.options(from: records)
        XCTAssertEqual(options.map(\.id), ["gpt-6-astra-high", "gpt-6-astra-max", "gpt-6-astra-ultra"])

        try assertWire(
            raw: "gpt-6-astra-max",
            records: records,
            model: "gpt-6-astra",
            effort: "max",
            serviceTier: nil
        )
        try assertWire(
            raw: "gpt-6-astra-ultra",
            records: records,
            model: "gpt-6-astra",
            effort: "ultra",
            serviceTier: nil
        )
        try assertWire(
            raw: "gpt-6-astra-fast-max",
            records: records,
            model: "gpt-6-astra",
            effort: "max",
            serviceTier: "fast"
        )
        try assertWire(
            raw: "gpt-6-astra-fast-ultra",
            records: records,
            model: "gpt-6-astra",
            effort: "ultra",
            serviceTier: "fast"
        )

        let persistentRecords = [record("gpt-6.3-astra", efforts: ["ultra", "persistent"])]
        XCTAssertEqual(
            CodexDynamicModelMapper.options(from: persistentRecords).map(\.id),
            ["gpt-6.3-astra-ultra", "gpt-6.3-astra-persistent"]
        )
        try assertWire(
            raw: "gpt-6.3-astra-persistent",
            records: persistentRecords,
            model: "gpt-6.3-astra",
            effort: "persistent",
            serviceTier: nil
        )
        try assertWire(
            raw: "gpt-6.3-astra-fast-persistent",
            records: persistentRecords,
            model: "gpt-6.3-astra",
            effort: "persistent",
            serviceTier: "fast"
        )
    }

    func testDefaultRepeatedAndUnknownEffortsRetainTolerantMapping() {
        let records = [record(
            "gpt-6-astra",
            efforts: [" unknown ", " ULTRA ", "ultra"],
            defaultEffort: " MAX ",
            isDefault: true
        )]

        let options = CodexDynamicModelMapper.options(from: records)
        XCTAssertEqual(options.map(\.id), ["gpt-6-astra-max", "gpt-6-astra-ultra"])
        XCTAssertEqual(options.map(\.isDefault), [true, false])
    }

    func testExactExtendedIDsWinMappingDisplayAndWireIdentity() throws {
        let records = [
            record("  GPT-6-ASTRA  ", efforts: [" MAX ", " ULTRA "]),
            record(" gPt-6-AsTrA-MaX ", displayName: "Literal Max Model", efforts: ["high"]),
            record(" gPt-6-AsTrA-Ultra ", displayName: "Literal Ultra Model", efforts: []),
            record("gpt-6.3-astra", efforts: ["persistent"]),
            record("gpt-6.3-astra-persistent", displayName: "Literal Persistent Model", efforts: [])
        ]

        let options = CodexDynamicModelMapper.options(from: records)
        XCTAssertEqual(
            Set(options.map(\.id)),
            [
                "GPT-6-ASTRA", "gPt-6-AsTrA-MaX-high", "gPt-6-AsTrA-Ultra",
                "gpt-6.3-astra", "gpt-6.3-astra-persistent"
            ]
        )
        XCTAssertEqual(
            CodexDynamicModelMapper.displayName(forModelID: " GPT-6-ASTRA-MAX ", records: records),
            "Literal Max Model"
        )
        XCTAssertEqual(
            CodexDynamicModelMapper.displayName(forModelID: " GPT-6-ASTRA-ULTRA ", records: records),
            "Literal Ultra Model"
        )

        try assertWire(
            raw: "gPt-6-AsTrA-MaX",
            records: records,
            model: "gPt-6-AsTrA-MaX",
            effort: nil,
            serviceTier: nil
        )
        try assertWire(
            raw: "gPt-6-AsTrA-Ultra",
            records: records,
            model: "gPt-6-AsTrA-Ultra",
            effort: nil,
            serviceTier: nil
        )
        try assertWire(
            raw: "gpt-6.3-astra-persistent",
            records: records,
            model: "gpt-6.3-astra-persistent",
            effort: nil,
            serviceTier: nil
        )
    }

    func testPersistentIsNeverRememberedAsLastUsedEffort() throws {
        let suiteName = "CodexDiscoveredEffortTests.lastUsed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        CodexAgentToolPreferences.setLastUsedReasoningEffort(.high, forModelRaw: "gpt-6.3-astra", defaults: defaults)
        CodexAgentToolPreferences.setLastUsedReasoningEffort(.persistent, forModelRaw: "gpt-6.3-astra", defaults: defaults)

        XCTAssertEqual(
            CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug(defaults: defaults),
            ["gpt-6.3-astra": .high]
        )
        XCTAssertEqual(CodexAgentToolPreferences.lastUsedReasoningEffort(defaults: defaults), .high)
    }

    #if DEBUG
        @MainActor
        func testNewChatFromPersistentChatStartsAtRememberedEffort() throws {
            let discovery = CodexDiscoveryTestState.capture()
            defer { discovery.restore() }
            CodexDiscoveryTestState.setDiscoveredModels([CodexDiscoveryTestState.remoteModel(
                "gpt-6.3-astra",
                efforts: ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"],
                defaultEffort: "low",
                isDefault: true
            )])
            let storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("CodexDiscoveredEffortTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: storageRoot) }
            let viewModel = startupTestMakeViewModel(
                storageRoot: storageRoot,
                readiness: StartupTestGatedReadiness(gatedCalls: []),
                controller: StartupTestCodexController(gatesStartup: false)
            )
            // The in-memory values are what runs started without an effort read first.
            let coordinator = viewModel.test_codexCoordinator
            coordinator.recordLastUsedReasoningEffort(.high, forModelRaw: "gpt-6.3-astra")
            coordinator.recordLastUsedReasoningEffort(.persistent, forModelRaw: "gpt-6.3-astra")

            let persistentChat = startupTestCodexSession()
            persistentChat.selectedModelRaw = "gpt-6.3-astra"
            persistentChat.selectedReasoningEffortRaw = "persistent"
            viewModel.test_installLiveSession(persistentChat)
            viewModel.test_setCurrentTabIDOverride(persistentChat.tabID)
            defer { viewModel.test_setCurrentTabIDOverride(nil) }
            viewModel.applySessionToBindings(persistentChat)
            XCTAssertEqual(viewModel.selectedReasoningEffortRaw, "persistent")

            let newChat = viewModel.session(for: UUID())

            XCTAssertEqual(newChat.selectedModelRaw, "gpt-6.3-astra")
            XCTAssertEqual(newChat.selectedReasoningEffortRaw, "high")
            XCTAssertEqual(persistentChat.selectedReasoningEffortRaw, "persistent")
            XCTAssertEqual(viewModel.selectedReasoningEffortRaw, "persistent")
        }

        /// A model missing from the list borrows the default model's efforts, but not Persistent.
        /// Exactly advertised standard and Fast models offer it, but never as their default.
        @MainActor
        func testUnlistedModelDoesNotBorrowPersistent() throws {
            let discovery = CodexDiscoveryTestState.capture()
            defer { discovery.restore() }
            // A Persistent default exercises the defaults as well as the offered efforts.
            CodexDiscoveryTestState.setDiscoveredModels([CodexDiscoveryTestState.remoteModel(
                "gpt-6.3-astra",
                efforts: ["low", "high", "persistent"],
                defaultEffort: "persistent",
                isDefault: true
            )])
            let storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("CodexDiscoveredEffortTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: storageRoot) }
            let viewModel = startupTestMakeViewModel(
                storageRoot: storageRoot,
                readiness: StartupTestGatedReadiness(gatedCalls: []),
                controller: StartupTestCodexController(gatesStartup: false)
            )
            let coordinator = viewModel.test_codexCoordinator
            coordinator.recordLastUsedReasoningEffort(.high, forModelRaw: "private-model")

            XCTAssertEqual(coordinator.reasoningEffortOptions(forModelRaw: "private-model", agentKind: .codexExec), [.low, .high])
            XCTAssertEqual(coordinator.defaultReasoningEffort(forModelRaw: "private-model", agentKind: .codexExec), .low)
            let chat = startupTestCodexSession()
            chat.selectedReasoningEffortRaw = "persistent"
            for (model, expectedEffort) in [
                ("private-model", "high"),
                ("gpt-6.3-astra", "persistent"),
                ("gpt-6.3-astra-fast", "persistent")
            ] {
                chat.selectedModelRaw = model
                XCTAssertEqual(coordinator.effectiveCodexSelection(for: chat).reasoningEffort, expectedEffort, model)
                if model != "private-model" {
                    XCTAssertEqual(
                        coordinator.reasoningEffortOptions(forModelRaw: model, agentKind: .codexExec),
                        [.low, .high, .persistent],
                        model
                    )
                    XCTAssertEqual(coordinator.defaultReasoningEffort(forModelRaw: model, agentKind: .codexExec), .low, model)
                }
            }
        }
    #endif

    /// Pickers that save a default leave out Persistent, Fast included, while the list that Agent
    /// Mode, `list_agents`, and `agent_run` read keeps it. The filter follows the list that built
    /// the options, such as the one Context Builder passes in, even when the stored list disagrees,
    /// so a model whose own ID ends in `-persistent` stays.
    func testSavedDefaultPickersLeaveOutPersistentThatRunsKeep() {
        let discovery = CodexDiscoveryTestState.capture()
        defer { discovery.restore() }
        let withPersistent = CodexDiscoveryTestState.remoteModel(
            "gpt-6.3-astra",
            efforts: ["low", "high", "persistent"],
            defaultEffort: "low",
            isDefault: true
        )
        let withoutPersistent = CodexDiscoveryTestState.remoteModel(
            "gpt-6.3-astra",
            efforts: ["low", "high"],
            defaultEffort: "low",
            isDefault: true
        )
        let literalPersistentModel = CodexDiscoveryTestState.remoteModel("gpt-6.3-astra-persistent", efforts: [])
        let synthesizedPersistentIDs: Set = ["gpt-6.3-astra-persistent", "gpt-6.3-astra-fast-persistent"]
        let availability = AgentModelCatalog.AvailabilityContext()
        func raws(saved: Bool, preferred: [CodexAppServerClient.RemoteModel]?) -> [String] {
            let options = saved
                ? AgentModelCatalog.savedDefaultOptions(for: .codexExec, availability: availability, codexDynamicModels: preferred)
                : AgentModelCatalog.options(for: .codexExec, availability: availability, codexDynamicModels: preferred)
            return options.map(\.rawValue)
        }

        CodexDiscoveryTestState.setDiscoveredModels([withPersistent])
        let chatRaws = AIModel.modelsForProvider(.codex).map(\.rawValue)
        XCTAssertTrue(chatRaws.contains("codex_custom_gpt-6.3-astra-high"), "\(chatRaws)")
        XCTAssertTrue(chatRaws.contains("codex_custom_gpt-6.3-astra-fast-high"), "\(chatRaws)")
        XCTAssertFalse(chatRaws.contains { $0.contains("persistent") }, "\(chatRaws)")

        for (label, stored, preferred) in [
            ("stored list", [withPersistent], nil),
            ("preferred list only", [withoutPersistent], [withPersistent])
        ] as [(String, [CodexAppServerClient.RemoteModel], [CodexAppServerClient.RemoteModel]?)] {
            CodexDiscoveryTestState.setDiscoveredModels(stored)
            let runRaws = raws(saved: false, preferred: preferred)
            XCTAssertTrue(runRaws.contains("gpt-6.3-astra-persistent"), "\(label): \(runRaws)")
            XCTAssertTrue(runRaws.contains("gpt-6.3-astra-fast-persistent"), "\(label): \(runRaws)")
            XCTAssertEqual(raws(saved: true, preferred: preferred), runRaws.filter { !synthesizedPersistentIDs.contains($0) }, label)
        }

        CodexDiscoveryTestState.setDiscoveredModels([withPersistent])
        let literalSavedRaws = raws(saved: true, preferred: [withoutPersistent, literalPersistentModel])
        XCTAssertTrue(literalSavedRaws.contains("gpt-6.3-astra-persistent"), "\(literalSavedRaws)")
        XCTAssertFalse(literalSavedRaws.contains("gpt-6.3-astra-fast-persistent"), "\(literalSavedRaws)")
    }

    func testPlainFastIdentityWinsOverSyntheticFastVariant() throws {
        let baseModelID = "gpt-6-example"
        XCTAssertEqual(CodexServiceTierVariantCatalog.fastVariantID(
            baseModelID: baseModelID,
            reasoningEffort: nil,
            discoveredRecords: []
        ), "gpt-6-example-fast")

        let records = [
            record(baseModelID, efforts: []),
            record(" GPT-6-EXAMPLE-FAST ", displayName: "Literal Fast Model", efforts: [])
        ]

        XCTAssertNil(CodexServiceTierVariantCatalog.fastVariantID(
            baseModelID: baseModelID,
            reasoningEffort: nil,
            discoveredRecords: records
        ))
        try assertWire(
            raw: "gpt-6-example-fast",
            records: records,
            model: "gpt-6-example-fast",
            effort: nil,
            serviceTier: nil
        )
    }

    func testFastCompoundUsesExactCandidateCapabilitiesBeforeStrippedBase() throws {
        let fastRecords = [
            record("gpt-6-astra", efforts: ["max"]),
            record("gpt-6-astra-fast", efforts: ["ultra"])
        ]
        try assertWire(
            raw: "gpt-6-astra-fast-ultra",
            records: fastRecords,
            model: "gpt-6-astra-fast",
            effort: "ultra",
            serviceTier: nil
        )

        let baseRecords = [record("gpt-6-astra", efforts: ["ultra"])]
        try assertWire(
            raw: "gpt-6-astra-fast-ultra",
            records: baseRecords,
            model: "gpt-6-astra",
            effort: "ultra",
            serviceTier: "fast"
        )
    }

    func testExactFastEffortIdentitySuppressesConflictingSyntheticOption() throws {
        let records = [
            record("gpt-6-astra", efforts: ["ultra"]),
            record(" GPT-6-ASTRA-FAST-ULTRA ", displayName: "Literal Fast Ultra", efforts: [])
        ]

        XCTAssertNil(CodexServiceTierVariantCatalog.fastVariantID(
            baseModelID: "gpt-6-astra",
            reasoningEffort: .ultra,
            discoveredRecords: records
        ))
        try assertWire(
            raw: "gpt-6-astra-fast-ultra",
            records: records,
            model: "gpt-6-astra-fast-ultra",
            effort: nil,
            serviceTier: nil
        )
    }

    func testUnsupportedExtendedSuffixPassesThroughWithoutMetadata() throws {
        let records = [record("gpt-6-astra", efforts: ["max"])]
        try assertWire(
            raw: "gpt-6-astra-ultra",
            records: records,
            model: "gpt-6-astra-ultra",
            effort: nil,
            serviceTier: nil
        )
    }

    func testOrdinaryLegacyParsingDoesNotLoadDiscoveryMetadata() {
        var loadCount = 0
        func discoveryRecords() -> [CodexDynamicModelRecord] {
            loadCount += 1
            return []
        }

        let selection = CodexModelSpecifier(raw: "gpt-5.4-high", discoveredRecords: discoveryRecords())
        XCTAssertEqual(selection.baseModel, "gpt-5.4")
        XCTAssertEqual(selection.reasoningEffort, .high)
        XCTAssertEqual(loadCount, 0)
    }

    func testLegacySelectionsKeepFrozenParsingBehavior() throws {
        let cases: [(raw: String, model: String, effort: String?)] = [
            ("gpt-5.6-sol-ultra", "gpt-5.6-sol", "ultra"),
            ("gpt-5.6-luna-max", "gpt-5.6-luna", "max"),
            ("gpt-5.1-codex-max-high", "gpt-5.1-codex-max", "high"),
            ("gpt-5.1-codex-max", "gpt-5.1-codex-max", nil)
        ]

        for value in cases {
            try assertWire(
                raw: value.raw,
                records: [],
                model: value.model,
                effort: value.effort,
                serviceTier: nil
            )
        }
    }

    func testDecodeCacheAndPersistedSelectionTrackMutationRemovalCorruptionAndSuites() throws {
        let firstSuite = "CodexDiscoveredEffortTests.first.\(UUID().uuidString)"
        let secondSuite = "CodexDiscoveredEffortTests.second.\(UUID().uuidString)"
        let first = try XCTUnwrap(UserDefaults(suiteName: firstSuite))
        let second = try XCTUnwrap(UserDefaults(suiteName: secondSuite))
        defer {
            first.removePersistentDomain(forName: firstSuite)
            second.removePersistentDomain(forName: secondSuite)
        }

        XCTAssertTrue(CodexDynamicModelStore.load(defaults: first).isEmpty)
        CodexDynamicModelStore.save([remoteModel("gpt-6-astra", effort: "max")], defaults: first)
        let maxRecords = CodexDynamicModelStore.load(defaults: first)
        XCTAssertEqual(maxRecords.first?.defaultReasoningEffort, "max")
        XCTAssertEqual(CodexDynamicModelMapper.options(from: maxRecords).map(\.id), ["gpt-6-astra-max"])
        try assertWire(
            raw: "gpt-6-astra-max",
            records: maxRecords,
            model: "gpt-6-astra",
            effort: "max",
            serviceTier: nil
        )

        CodexDynamicModelStore.save([remoteModel("gpt-6-astra", effort: "ultra")], defaults: first)
        let ultraRecords = CodexDynamicModelStore.load(defaults: first)
        XCTAssertEqual(ultraRecords.first?.defaultReasoningEffort, "ultra")
        XCTAssertEqual(CodexDynamicModelMapper.options(from: ultraRecords).map(\.id), ["gpt-6-astra-ultra"])
        try assertWire(
            raw: "gpt-6-astra-ultra",
            records: ultraRecords,
            model: "gpt-6-astra",
            effort: "ultra",
            serviceTier: nil
        )

        CodexDynamicModelStore.save([remoteModel("gpt-other", effort: "high")], defaults: second)
        XCTAssertEqual(CodexDynamicModelStore.load(defaults: second).map(\.id), ["gpt-other"])
        XCTAssertEqual(CodexDynamicModelStore.load(defaults: first).map(\.id), ["gpt-6-astra"])

        first.removePersistentDomain(forName: firstSuite)
        XCTAssertTrue(CodexDynamicModelStore.load(defaults: first).isEmpty)

        CodexDynamicModelStore.save([remoteModel("gpt-6-astra", effort: "max")], defaults: first)
        XCTAssertEqual(CodexDynamicModelStore.load(defaults: first).map(\.id), ["gpt-6-astra"])
        first.set(Data("not-json".utf8), forKey: "CodexDynamicModelRecords")
        XCTAssertTrue(CodexDynamicModelStore.load(defaults: first).isEmpty)
    }

    func testPreferredLiveResolutionUsesProvidedRecordsInsteadOfAmbientCache() throws {
        let defaults = UserDefaults.standard
        let storageKey = "CodexDynamicModelRecords"
        let discoveryState = CodexDiscoveryTestState.capture()
        defer { discoveryState.restore() }

        let preferredModels = [remoteModel("gpt-6-astra", effort: "ultra")]
        let preferredRecords = CodexDynamicModelStore.canonicalRecords(from: preferredModels)
        let cacheCases: [(name: String, models: [CodexAppServerClient.RemoteModel])] = [
            ("empty", []),
            ("stale exact Fast", [
                remoteModel("gpt-6-astra", effort: "ultra"),
                remoteModel("gpt-6-astra-fast-ultra", effort: "high")
            ])
        ]

        for cacheCase in cacheCases {
            CodexDynamicModelStore.save(cacheCase.models)
            _ = CodexDynamicModelStore.load()
            let cacheDataBeforeResolution = defaults.data(forKey: storageKey)

            let registry = AgentCodexModelRegistry()
            let options = registry.resolvedOptions(
                staticOptions: [],
                preferredLiveModels: preferredModels
            )
            XCTAssertEqual(
                options.map(\.rawValue),
                ["default", "gpt-6-astra-ultra", "gpt-6-astra-fast-ultra"],
                cacheCase.name
            )
            let displayNames = Dictionary(uniqueKeysWithValues: options.map { ($0.rawValue, $0.displayName) })
            XCTAssertEqual(displayNames["gpt-6-astra-ultra"], "GPT-6 Astra Ultra", cacheCase.name)
            XCTAssertEqual(displayNames["gpt-6-astra-fast-ultra"], "GPT-6 Astra Fast Ultra", cacheCase.name)
            try assertWire(
                raw: "gpt-6-astra-ultra",
                records: preferredRecords,
                model: "gpt-6-astra",
                effort: "ultra",
                serviceTier: nil
            )
            try assertWire(
                raw: "gpt-6-astra-fast-ultra",
                records: preferredRecords,
                model: "gpt-6-astra",
                effort: "ultra",
                serviceTier: "fast"
            )
            XCTAssertEqual(defaults.data(forKey: storageKey), cacheDataBeforeResolution, cacheCase.name)
            XCTAssertTrue(registry.currentLiveModels().isEmpty, cacheCase.name)
        }
    }

    func testAdvertisedFastModelKeepsItsOwnIdentityInEveryStep() throws {
        let discoveryState = CodexDiscoveryTestState.capture()
        defer { discoveryState.restore() }
        CodexDiscoveryTestState.setDiscoveredModels([])

        let advertised = [
            CodexDiscoveryTestState.remoteModel("gpt-5.6-fast", efforts: []),
            CodexDiscoveryTestState.remoteModel("gpt-5.6-luna", efforts: [])
        ]
        let staticOption = AgentModelOption(
            rawValue: "gpt-5.6-sol-low",
            displayName: "GPT-5.6 Sol Low",
            description: nil,
            isPlaceholderDefault: false,
            isProviderDefault: false
        )

        let options = AgentCodexModelRegistry().resolvedOptions(
            staticOptions: [staticOption],
            preferredLiveModels: advertised
        )

        let ids = options.map(\.rawValue)
        XCTAssertEqual(options.first { $0.rawValue == "gpt-5.6-fast" }?.displayName, "GPT-5.6 Fast")
        let fastIndex = try XCTUnwrap(ids.firstIndex(of: "gpt-5.6-fast"))
        let lunaIndex = try XCTUnwrap(ids.firstIndex(of: "gpt-5.6-luna"))
        XCTAssertLessThan(fastIndex, lunaIndex)
        XCTAssertTrue(ids.contains("gpt-5.6-sol-low"))
    }

    private func assertWire(
        raw: String,
        records: [CodexDynamicModelRecord],
        model: String,
        effort: String?,
        serviceTier: String?
    ) throws {
        let specifier = CodexModelSpecifier(raw: raw, discoveredRecords: records)
        XCTAssertEqual(specifier.appServerModelParam, model, raw)
        XCTAssertEqual(specifier.appServerEffortParam, effort, raw)
        XCTAssertEqual(specifier.appServerServiceTierParam, serviceTier, raw)
        XCTAssertEqual(specifier.cliModelArgs, ["--model", model], raw)
        XCTAssertEqual(
            specifier.cliReasoningConfigArgs,
            effort.map { ["-c", "model_reasoning_effort=\($0)"] } ?? [],
            raw
        )
        XCTAssertEqual(
            specifier.cliServiceTierConfigArgs,
            serviceTier.map { ["-c", "service_tier=\($0)"] } ?? [],
            raw
        )
    }

    private func record(
        _ id: String,
        displayName: String? = nil,
        efforts: [String],
        defaultEffort: String? = nil,
        isDefault: Bool = false
    ) -> CodexDynamicModelRecord {
        CodexDynamicModelRecord(
            id: id,
            model: id,
            displayName: displayName ?? id,
            description: "",
            isDefault: isDefault,
            supportedReasoningEfforts: efforts.map {
                .init(reasoningEffort: $0, description: "")
            },
            defaultReasoningEffort: defaultEffort
        )
    }

    private func remoteModel(_ id: String, effort: String) -> CodexAppServerClient.RemoteModel {
        CodexAppServerClient.RemoteModel(
            id: id,
            model: id,
            displayName: id,
            description: "",
            isDefault: false,
            supportedReasoningEfforts: [.init(reasoningEffort: effort, description: "")],
            defaultReasoningEffort: effort
        )
    }
}
