import Foundation

final class AgentCodexModelRegistry {
    static let shared = AgentCodexModelRegistry()

    private let lock = NSLock()
    private var liveModels: [CodexAppServerClient.RemoteModel] = []
    private var liveModelSignature: [CodexDynamicModelRecord] = []

    init() {}

    @discardableResult
    func updateLiveModels(_ models: [CodexAppServerClient.RemoteModel]) -> Bool {
        let signature = CodexDynamicModelStore.canonicalRecords(from: models)
        let normalized = remoteModels(from: signature)

        lock.lock()
        let didChange = signature != liveModelSignature
        if didChange {
            liveModels = normalized
            liveModelSignature = signature
        }
        lock.unlock()

        guard didChange else { return false }
        CodexDynamicModelStore.save(normalized)
        return true
    }

    func currentLiveModels() -> [CodexAppServerClient.RemoteModel] {
        lock.lock()
        defer { lock.unlock() }
        return liveModels
    }

    func resolvedOptions(
        staticOptions: [AgentModelOption],
        preferredLiveModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> [AgentModelOption] {
        // `updateLiveModels` publishes the live list before it saves the stored list. Every step of a build
        // takes this one list, so a build that lands between the two writes can't mix them.
        let liveRecords = preferredLiveModels.map(CodexDynamicModelStore.canonicalRecords(from:))
            ?? currentLiveRecords()
        let records = liveRecords.isEmpty ? CodexDynamicModelStore.load() : liveRecords
        return resolvedOptions(dynamicRecords: records, staticOptions: staticOptions)
    }

    private func currentLiveRecords() -> [CodexDynamicModelRecord] {
        lock.lock()
        defer { lock.unlock() }
        return liveModelSignature
    }

    private func resolvedOptions(
        dynamicRecords: [CodexDynamicModelRecord],
        staticOptions: [AgentModelOption]
    ) -> [AgentModelOption] {
        guard !dynamicRecords.isEmpty else {
            return codexOptionsByAddingFastVariants(staticOptions, discoveredRecords: dynamicRecords)
        }
        let dynamicOptions = codexDynamicOptions(from: CodexDynamicModelMapper.options(from: dynamicRecords))
        let dynamicOptionsWithFastVariants = codexOptionsByAddingFastVariants(
            dynamicOptions,
            discoveredRecords: dynamicRecords
        )
        if shouldBackfillRecommendedDefaults(dynamicOptionsWithFastVariants, discoveredRecords: dynamicRecords) {
            let staticOptionsWithFastVariants = codexOptionsByAddingFastVariants(
                staticOptions,
                discoveredRecords: dynamicRecords
            )
            return mergeCodexOptions(
                primary: dynamicOptionsWithFastVariants,
                fallback: staticOptionsWithFastVariants,
                discoveredRecords: dynamicRecords
            )
        }
        return dynamicOptionsWithFastVariants
    }

    private func codexOptionsByAddingFastVariants(
        _ options: [AgentModelOption],
        discoveredRecords: [CodexDynamicModelRecord]
    ) -> [AgentModelOption] {
        options + synthesizedFastAgentOptions(from: options, discoveredRecords: discoveredRecords)
    }

    private func synthesizedFastAgentOptions(
        from options: [AgentModelOption],
        discoveredRecords: [CodexDynamicModelRecord]
    ) -> [AgentModelOption] {
        var synthesized: [AgentModelOption] = []
        var seen = Set(options.map { $0.rawValue.lowercased() })

        for option in options where !option.isPlaceholderDefault {
            let specifier = CodexModelSpecifier(raw: option.rawValue, discoveredRecords: discoveredRecords)
            guard specifier.serviceTier == nil,
                  let baseModel = specifier.baseModel,
                  let fastID = CodexServiceTierVariantCatalog.fastVariantID(
                      baseModelID: baseModel,
                      reasoningEffort: specifier.reasoningEffort,
                      discoveredRecords: discoveredRecords
                  ),
                  seen.insert(fastID.lowercased()).inserted else { continue }

            synthesized.append(AgentModelOption(
                rawValue: fastID,
                displayName: fastDisplayName(
                    for: option,
                    reasoningEffort: specifier.reasoningEffort,
                    discoveredRecords: discoveredRecords
                ),
                description: fastDescription(for: option.description),
                isPlaceholderDefault: false,
                isProviderDefault: false,
                supportedReasoningEfforts: specifier.reasoningEffort == nil ? option.supportedReasoningEfforts : [],
                defaultReasoningEffort: specifier.reasoningEffort == nil ? option.defaultReasoningEffort : nil
            ))
        }

        return synthesized
    }

    private func fastDisplayName(
        for option: AgentModelOption,
        reasoningEffort: CodexReasoningEffort?,
        discoveredRecords: [CodexDynamicModelRecord]
    ) -> String {
        let baseLabel = AIModel.stripCodexReasoningSuffix(from: option.displayName, discoveredRecords: discoveredRecords)
        let fastLabel = baseLabel.range(of: " fast", options: [.caseInsensitive, .backwards]) == nil
            ? "\(baseLabel) Fast"
            : baseLabel
        if let reasoningEffort {
            return "\(fastLabel) \(reasoningEffort.displayName)"
        }
        return fastLabel
    }

    private func fastDescription(for description: String?) -> String {
        let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return CodexServiceTierVariantCatalog.fastCostWarningText }
        return "\(trimmed) \(CodexServiceTierVariantCatalog.fastCostWarningText)"
    }

    private func codexDynamicOptions(
        from dynamicOptions: [CodexDynamicModelOption]
    ) -> [AgentModelOption] {
        var options: [AgentModelOption] = [
            AgentModelOption(
                rawValue: AgentModel.defaultModel.rawValue,
                displayName: AgentModel.defaultModel.displayName,
                description: AgentModel.defaultModel.description,
                isPlaceholderDefault: true,
                isProviderDefault: false
            )
        ]

        let mapped = dynamicOptions.map { model in
            AgentModelOption(
                rawValue: model.id,
                displayName: model.displayName,
                description: model.description,
                isPlaceholderDefault: false,
                isProviderDefault: model.isDefault
            )
        }
        options.append(contentsOf: mapped)
        return options
    }

    private func mergeCodexOptions(
        primary: [AgentModelOption],
        fallback: [AgentModelOption],
        discoveredRecords: [CodexDynamicModelRecord]
    ) -> [AgentModelOption] {
        var merged = primary
        var seen = Set(primary.flatMap { codexEquivalenceKeys(for: $0.rawValue, discoveredRecords: discoveredRecords) })
        for option in fallback {
            let keys = codexEquivalenceKeys(for: option.rawValue, discoveredRecords: discoveredRecords)
            guard !keys.isEmpty, keys.allSatisfy({ !seen.contains($0) }) else { continue }
            seen.formUnion(keys)
            merged.append(option)
        }
        return merged
    }

    private func shouldBackfillRecommendedDefaults(
        _ options: [AgentModelOption],
        discoveredRecords: [CodexDynamicModelRecord]
    ) -> Bool {
        let keys = Set(options.flatMap { codexEquivalenceKeys(for: $0.rawValue, discoveredRecords: discoveredRecords) })
        let requiredKeyGroups: [[String]] = [
            ["gpt-5.6-sol-low", "gpt-5.6-low"],
            ["gpt-5.6-sol-medium", "gpt-5.6-medium"],
            ["gpt-5.6-sol-high", "gpt-5.6-high"],
            ["gpt-5.3-codex"]
        ]
        return requiredKeyGroups.contains { group in
            !group.contains { keys.contains($0) }
        }
    }

    private func codexEquivalenceKeys(
        for rawValue: String,
        discoveredRecords: [CodexDynamicModelRecord]
    ) -> Set<String> {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return [] }
        var keys: Set<String> = [normalized]
        let specifier = CodexModelSpecifier(raw: normalized, discoveredRecords: discoveredRecords)
        if let base = specifier.baseModel?.lowercased() {
            if base == "gpt-5.3-codex",
               specifier.reasoningEffort == nil || specifier.reasoningEffort == .medium
            {
                keys.insert("gpt-5.3-codex")
            }
            if base == "gpt-5.6" || base == "gpt-5.6-sol" {
                let canonicalBase = "gpt-5.6-sol"
                if let effort = specifier.reasoningEffort {
                    keys.insert("\(canonicalBase)-\(effort.rawValue)")
                    keys.insert("gpt-5.6-\(effort.rawValue)")
                } else {
                    keys.insert(canonicalBase)
                    keys.insert("gpt-5.6")
                    for effort in [CodexReasoningEffort.low, .medium, .high] {
                        keys.insert("\(canonicalBase)-\(effort.rawValue)")
                        keys.insert("gpt-5.6-\(effort.rawValue)")
                    }
                }
            }
        }
        return keys
    }

    private func remoteModels(
        from records: [CodexDynamicModelRecord]
    ) -> [CodexAppServerClient.RemoteModel] {
        records.map { record in
            CodexAppServerClient.RemoteModel(
                id: record.id,
                model: record.model,
                displayName: record.displayName,
                description: record.description,
                isDefault: record.isDefault,
                supportedReasoningEfforts: record.supportedReasoningEfforts.map {
                    CodexAppServerClient.RemoteReasoningEffort(
                        reasoningEffort: $0.reasoningEffort,
                        description: $0.description
                    )
                },
                defaultReasoningEffort: record.defaultReasoningEffort
            )
        }
    }

    #if DEBUG
        @_spi(TestSupport)
        public func test_mergeCodexOptions(
            primary: [AgentModelOption],
            fallback: [AgentModelOption]
        ) -> [AgentModelOption] {
            mergeCodexOptions(primary: primary, fallback: fallback, discoveredRecords: CodexDynamicModelStore.load())
        }
    #endif
}
