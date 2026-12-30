import Foundation

/// The selectable models in a native Claude Code `initialize` response. The host owns catalog
/// policy, such as which models it already ships and how it names them.
public struct ClaudeNativeModelList: Equatable, Sendable {
    public struct Model: Equatable, Sendable {
        public let id: String
        public let displayName: String?
        public let description: String?
        /// Normalized effort names, such as `xhigh`. Empty when the model advertises none.
        public let supportedEffortLevels: Set<String>
    }

    /// Concrete models in the order Claude Code first reported them.
    public let models: [Model]
    /// Each alias, such as `opus` or `opus[1m]`, mapped to the concrete ID it resolves to.
    public let aliases: [String: String]
    /// An empty set explicitly disables effort. A missing key leaves the catalog default in place.
    public let reportedEfforts: [String: Set<String>]
    /// The reported rows reduced to model metadata, with sorted keys.
    public let storageJSON: String

    public init?(modelsJSON: String) {
        guard let rows = (try? JSONSerialization.jsonObject(with: Data(modelsJSON.utf8))) as? [Any] else { return nil }
        var order: [String] = []
        var choices: [String: (model: Model, priority: Int)] = [:]
        var disabled: Set<String> = []
        var resolutions: [String: String] = [:]
        var efforts: [String: Set<String>] = [:]
        var sanitized: [[String: Any]] = []

        for case let row as [String: Any] in rows {
            guard let value = Self.normalized(row["value"]) else { continue }
            let isDirect = Self.isConcreteID(value)
            let id: String
            if isDirect {
                id = value
            } else {
                guard let target = Self.normalized(row["resolvedModel"]), Self.isConcreteID(target) else { continue }
                id = Self.strippingLongContext(target)
            }

            // The CLI sends account and feature fields too; only model metadata is kept.
            var record: [String: Any] = ["value": value]
            if !isDirect {
                record["resolvedModel"] = id
            }
            if row["disabled"] as? Bool == true {
                if isDirect {
                    disabled.insert(id)
                    record["disabled"] = true
                    sanitized.append(record)
                }
                continue
            }
            if !isDirect {
                resolutions[value] = id
            }

            let levels = row["supportedEffortLevels"] as? [Any]
            let supportsEffort = row["supportsEffort"] as? Bool
            let advertised = Set((levels ?? []).compactMap { Self.normalized($0).flatMap(ClaudeCompatibleEffortEncodedModel.canonicalEffort) })
            let model = Model(
                id: id,
                // An alias row's name describes the alias, such as "Default (recommended)".
                displayName: isDirect ? row["displayName"] as? String : nil,
                description: row["description"] as? String,
                supportedEffortLevels: supportsEffort == false ? [] : advertised
            )
            if levels != nil || supportsEffort == false {
                efforts[value] = model.supportedEffortLevels
            }
            record["displayName"] = model.displayName
            record["description"] = model.description
            record["supportsEffort"] = supportsEffort
            if levels != nil {
                record["supportedEffortLevels"] = model.supportedEffortLevels.sorted()
            }
            sanitized.append(record)

            // A concrete row describes the model itself, so it wins over any alias that resolves to it.
            let priority = (isDirect ? 2 : 0) + (levels != nil || supportsEffort == false ? 1 : 0)
            if let current = choices[id] {
                guard current.priority < priority else { continue }
            } else {
                order.append(id)
            }
            choices[id] = (model, priority)
        }

        let models = order.compactMap { disabled.contains($0) ? nil : choices[$0]?.model }
        guard !models.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys])
        else { return nil }
        self.models = models
        aliases = resolutions.filter { !disabled.contains($0.value) }
        reportedEfforts = efforts.filter { !disabled.contains(resolutions[$0.key] ?? $0.key) }
        storageJSON = String(decoding: data, as: UTF8.self)
    }

    /// A versioned Claude model ID such as `claude-opus-5-6` or `claude-opus-5-6[1m]`. The context
    /// suffix is a modifier, not part of the version, and a colon never matches because the host
    /// encodes effort after one.
    public static func isConcreteID(_ id: String) -> Bool {
        let base = strippingLongContext(id)
        return base.contains(where: \.isNumber)
            // `\z`, not `$`, which would also match before a trailing newline.
            && base.range(of: #"^claude-[a-z0-9]+(?:[.-][a-z0-9]+)*\z"#, options: .regularExpression) != nil
    }

    public static func strippingLongContext(_ id: String) -> String {
        id.hasSuffix("[1m]") ? String(id.dropLast(4)) : id
    }

    private static func normalized(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.lowercased()
    }
}
