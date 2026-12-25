import Foundation

struct CodexModelSpecifier: Equatable {
    typealias ReasoningEffort = CodexReasoningEffort

    let baseModel: String?
    let reasoningEffort: ReasoningEffort?
    let serviceTier: String?

    init(baseModel: String?, reasoningEffort: ReasoningEffort?, serviceTier: String? = nil) {
        let normalizedBase = baseModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedBase, !normalizedBase.isEmpty, CodexModelIdentity.key(normalizedBase) != "default" {
            self.baseModel = normalizedBase
        } else {
            self.baseModel = nil
        }
        self.reasoningEffort = self.baseModel == nil ? nil : reasoningEffort
        self.serviceTier = self.baseModel == nil ? nil : serviceTier
    }

    init(
        raw: String?,
        discoveredRecords: @autoclosure () -> [CodexDynamicModelRecord] = CodexDynamicModelStore.load()
    ) {
        let parts = Self.splitLegacyModelID(raw, discoveredRecords: discoveredRecords())
        self.init(baseModel: parts.baseModel, reasoningEffort: parts.reasoningEffort, serviceTier: parts.serviceTier)
    }

    /// Whether `raw`, a Codex model ID or a Built-in Chat raw, selects an effort that
    /// `CodexReasoningEffort.isScopedToOneChat` keeps to one chat. Another provider's Built-in Chat
    /// model never does. A suffix that no model advertises yet counts, because a later model list
    /// can turn it into that effort, but a model with exactly this ID is an ordinary model.
    static func isScopedToOneChat(modelRaw raw: String) -> Bool {
        var modelID = raw
        if let chatModel = AIModel.fromModelName(raw) {
            guard case let .codexCustom(name) = chatModel else { return false }
            modelID = name
        }
        let key = CodexModelIdentity.key(modelID)
        guard CodexReasoningEffort.allCases.contains(where: {
            $0.isScopedToOneChat && key.hasSuffix("-\($0.rawValue)")
        }) else { return false }
        return !CodexDynamicModelStore.load().contains { CodexModelIdentity.key($0.id) == key }
    }

    static func splitLegacyModelID(
        _ raw: String?,
        discoveredRecords: @autoclosure () -> [CodexDynamicModelRecord] = CodexDynamicModelStore.load()
    ) -> (baseModel: String?, reasoningEffort: ReasoningEffort?, serviceTier: String?) {
        guard
            let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty,
            CodexModelIdentity.key(raw) != "default"
        else {
            return (nil, nil, nil)
        }

        // First strip any reasoning effort suffix. Legacy efforts remain broadly decoded for
        // stored selections such as `gpt-5.5-xhigh` and `gpt-5.1-codex-max-low`.
        // Discovery metadata gates extended efforts so legitimate model-family suffixes such as
        // `gpt-5.1-codex-max` remain intact while uncatalogued families stay raw.
        let suffixes: [(suffix: String, effort: ReasoningEffort)] = [
            ("-xhigh", .xhigh),
            ("-maximum", .max),
            ("-persistent", .persistent),
            ("-ultra", .ultra),
            ("-max", .max),
            ("-medium", .medium),
            ("-minimal", .minimal),
            ("-high", .high),
            ("-none", .none),
            ("-low", .low)
        ]
        var base = raw
        var effort: ReasoningEffort? = nil
        let lowered = CodexModelIdentity.key(raw)
        for (suffix, candidateEffort) in suffixes where lowered.hasSuffix(suffix) {
            let candidate = String(raw.dropLast(suffix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { break }
            if !candidateEffort.requiresKnownFamilySupport || Self.supportsExtendedEffort(
                candidateEffort,
                forBaseCandidate: candidate,
                rawModel: raw,
                records: discoveredRecords()
            ) {
                base = candidate
                effort = candidateEffort
            }
            break
        }

        // Then check for a service tier infix (e.g. "gpt-5.4-fast" → base "gpt-5.4", tier "fast")
        let knownTiers = [CodexServiceTierVariantCatalog.fastServiceTier]
        var tier: String? = nil
        let baseLowered = CodexModelIdentity.key(base)
        for knownTier in knownTiers {
            let tierSuffix = "-\(knownTier)"
            if baseLowered.hasSuffix(tierSuffix) {
                // A discovered model ending in `-fast` owns that exact wire identity.
                guard !discoveredRecords().contains(where: { CodexModelIdentity.key($0.id) == baseLowered }) else {
                    break
                }
                let strippedBase = String(base.dropLast(tierSuffix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !strippedBase.isEmpty {
                    base = strippedBase
                    tier = knownTier
                    break
                }
            }
        }

        return (base, effort, tier)
    }

    private static func supportsExtendedEffort(
        _ effort: ReasoningEffort,
        forBaseCandidate candidate: String,
        rawModel: String,
        records: [CodexDynamicModelRecord]
    ) -> Bool {
        // Exact advertised identifiers are real models, not inferred effort variants.
        let rawKey = CodexModelIdentity.key(rawModel)
        if records.contains(where: { CodexModelIdentity.key($0.id) == rawKey }) {
            return false
        }

        let candidateKey = CodexModelIdentity.key(candidate)
        let strippedKey = CodexModelIdentity.key(serviceTierStrippedBase(candidate))
        let candidateRecord = records.first(where: { CodexModelIdentity.key($0.id) == candidateKey })
        let capabilityRecord = candidateRecord
            ?? records.first(where: { CodexModelIdentity.key($0.id) == strippedKey })
        if let capabilityRecord {
            let advertisedEfforts = capabilityRecord.supportedReasoningEfforts.map(\.reasoningEffort)
                + [capabilityRecord.defaultReasoningEffort].compactMap(\.self)
            if advertisedEfforts.compactMap(ReasoningEffort.parse).contains(effort) {
                return true
            }
        }

        // Backfilled GPT-6-generation and GPT-5.6 selections remain decodable when discovery is
        // unavailable or partial. GPT-6-generation Ultra and every Persistent selection need an
        // advertised capability.
        let supported: Set<ReasoningEffort>
        switch strippedKey {
        case "gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-luna", "gpt-6-astra":
            supported = [.max]
        case "gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra":
            supported = [.max, .ultra]
        case "gpt-5.6-luna":
            supported = [.max]
        default:
            return false
        }
        return supported.contains(effort)
    }

    private static func serviceTierStrippedBase(_ candidate: String) -> String {
        var base = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseLowered = CodexModelIdentity.key(base)
        for knownTier in [CodexServiceTierVariantCatalog.fastServiceTier] {
            let tierSuffix = "-\(knownTier)"
            if baseLowered.hasSuffix(tierSuffix) {
                let stripped = String(base.dropLast(tierSuffix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty {
                    base = stripped
                    break
                }
            }
        }
        return base
    }

    var cliModelArgs: [String] {
        guard let baseModel else { return [] }
        return ["--model", baseModel]
    }

    var cliReasoningConfigArgs: [String] {
        guard let reasoningEffort else { return [] }
        return ["-c", "model_reasoning_effort=\(reasoningEffort.rawValue)"]
    }

    var cliServiceTierConfigArgs: [String] {
        guard let supportedServiceTier else { return [] }
        return ["-c", "service_tier=\(supportedServiceTier)"]
    }

    var appServerModelParam: String? {
        baseModel
    }

    var appServerEffortParam: String? {
        reasoningEffort?.rawValue
    }

    var appServerServiceTierParam: String? {
        supportedServiceTier
    }

    private var supportedServiceTier: String? {
        guard let baseModel else { return nil }
        return CodexServiceTierVariantCatalog.supportedServiceTier(
            baseModelID: baseModel,
            serviceTier: serviceTier
        )
    }
}
