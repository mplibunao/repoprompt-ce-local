import Combine
import Foundation

/// Models outside the built-in catalog and the targets and efforts of Claude Code's "Latest" aliases.
struct ClaudeDiscoveredModels: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let id: String
        let displayName: String
        let description: String?
        let efforts: [ClaudeCodeEffortLevel]?

        var menuEfforts: [ClaudeCodeEffortLevel] {
            efforts ?? AgentModelCatalog.claudeMenuEffortOrder
        }
    }

    private(set) var entries: [Entry] = []
    private(set) var aliasTargets: [String: String] = [:]
    private(set) var aliasEfforts: [String: [ClaudeCodeEffortLevel]] = [:]
    private(set) var aliasVersions: [String: String] = [:]

    init() {}

    init?(modelsJSON: String) {
        guard let list = ClaudeCompatiblePluginNativeModelList(modelsJSON: modelsJSON) else { return nil }
        self.init(list)
    }

    init(_ list: ClaudeCompatiblePluginNativeModelList, namesOnly: Bool = false) {
        for (alias, id) in list.aliases {
            if let parsed = Self.familyAndVersion(id),
               parsed.family == ClaudeCompatiblePluginNativeModelList.strippingLongContext(alias)
            {
                aliasVersions[alias] = parsed.version
                guard !namesOnly else { continue }
                aliasTargets[alias] = Self.strippingDate(id)
                if let levels = list.reportedEfforts[alias] ?? list.reportedEfforts[id] {
                    aliasEfforts[alias] = AgentModelCatalog.claudeMenuEffortOrder.filter { levels.contains($0.rawValue) }
                }
            }
        }
        for alias in ["opus[1m]", "sonnet[1m]"] where aliasEfforts[alias] == nil {
            aliasEfforts[alias] = aliasEfforts[ClaudeCompatiblePluginNativeModelList.strippingLongContext(alias)]
        }
        entries = list.models.compactMap { model in
            guard Self.isUnknownConcreteID(model.id), !Self.isFormOfShippedModel(model.id) else { return nil }
            return Entry(
                id: model.id,
                displayName: Self.derivedName(model.id) ?? model.displayName ?? model.id,
                description: model.description,
                efforts: namesOnly ? nil : AgentModelCatalog.claudeMenuEffortOrder.filter { model.supportedEffortLevels.contains($0.rawValue) }
            )
        }
    }

    func entry(for baseModelRaw: String) -> Entry? {
        entries.first { $0.id.caseInsensitiveCompare(baseModelRaw) == .orderedSame }
    }

    func reportedEfforts(for baseModelRaw: String) -> [ClaudeCodeEffortLevel]? {
        aliasEfforts[baseModelRaw.lowercased()] ?? entry(for: baseModelRaw)?.efforts
    }

    /// A saved selection can outlive the list, so only a model the list describes constrains its effort.
    func supportedEffort(_ effort: ClaudeCodeEffortLevel?, for baseModelRaw: String?) -> ClaudeCodeEffortLevel? {
        guard let baseModelRaw, let effort, let efforts = reportedEfforts(for: baseModelRaw) else { return effort }
        return efforts.contains(effort) ? effort : nil
    }

    /// "Opus Latest High" becomes "Opus Latest (5.6) High" once the alias has a known version.
    func labeled(_ builtInName: String, alias: String?) -> String {
        guard let version = alias.flatMap({ aliasVersions[$0.lowercased()] }) else { return builtInName }
        return builtInName.replacingOccurrences(of: "Latest", with: "Latest (\(version))")
    }

    /// Names only what the list adds; nil leaves the built-in name in place. A saved model keeps a
    /// readable name after the list stops reporting it.
    func displayName(forBaseModelRaw raw: String) -> String? {
        let id = raw.lowercased()
        if let builtIn = AgentModel(rawValue: id) {
            return aliasVersions[id] == nil ? nil : labeled(builtIn.displayName, alias: id)
        }
        guard Self.isUnknownConcreteID(id) else { return nil }
        return entry(for: id)?.displayName ?? Self.derivedName(id) ?? id
    }

    /// A well-formed Claude model ID that isn't exactly one of the app's raw values. The match is
    /// exact because a selection is resolved by its raw value, so a built-in model saved with `[1m]`
    /// or a date is unknown too. It ignores the stored list on purpose, so a saved choice survives an
    /// empty cache or a later list without it.
    static func isUnknownConcreteID(_ raw: String) -> Bool {
        let id = raw.lowercased()
        return ClaudeCompatiblePluginNativeModelList.isConcreteID(id) && !shippedIDs.contains(id)
    }

    /// A reported model that is a built-in one with `[1m]` or a date added, which would only repeat
    /// a built-in row.
    private static func isFormOfShippedModel(_ id: String) -> Bool {
        shippedIDs.contains(strippingDate(ClaudeCompatiblePluginNativeModelList.strippingLongContext(id)))
    }

    /// Read from the static model list, not the merged catalog: the catalog reads this store, and the
    /// store decodes its saved list while holding its lock.
    private static let shippedIDs = Set(AgentModel.modelsForAgent(.claudeCode).map(\.rawValue))

    private static func strippingDate(_ id: String) -> String {
        id.replacingOccurrences(of: #"-[0-9]{8}$"#, with: "", options: .regularExpression)
    }

    private static func familyAndVersion(_ id: String) -> (family: String, version: String)? {
        let parts = strippingDate(ClaudeCompatiblePluginNativeModelList.strippingLongContext(id))
            .split(separator: "-")
            .dropFirst()
        let version = parts.dropFirst()
        guard let family = parts.first, family.allSatisfy(\.isLetter), !version.isEmpty,
              version.allSatisfy({ $0.allSatisfy { $0.isNumber || $0 == "." } })
        else { return nil }
        return (String(family), version.joined(separator: "."))
    }

    private static func derivedName(_ id: String) -> String? {
        familyAndVersion(id).map { "\($0.family.capitalized) \($0.version)\(id.hasSuffix("[1m]") ? " (1M)" : "")" }
    }
}

/// Holds the last usable model list that native Claude Code reported, and saves it for the next
/// launch. Catalog reads happen off the main actor too, so the value sits behind a lock.
final class ClaudeDiscoveredModelStore: @unchecked Sendable {
    /// Task-local so a test can bind its own store without touching the user's defaults.
    @TaskLocal static var current: ClaudeDiscoveredModelStore = .init(defaults: .standard)

    static let storageKey = "ClaudeCodeDiscoveredModelsJSON"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private let changeSubject = PassthroughSubject<Void, Never>()
    /// Guarded by `lock`. Loaded from `defaults` on first read.
    private var loaded: ClaudeDiscoveredModels?
    @MainActor private var lastReport: ContinuousClock.Instant?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var models: ClaudeDiscoveredModels {
        lock.withLock { loadedLocked() }
    }

    /// The first report confirms the cached names. Later reports publish only changes.
    /// Subscribers act on the main actor without a queue hop, which would run outside a
    /// store bound as `current` for the sender's task.
    var changes: AnyPublisher<Void, Never> {
        changeSubject.eraseToAnyPublisher()
    }

    /// Only native Claude Code's list describes the user's own subscription; a compatible backend
    /// runs the same CLI against another service.
    @MainActor
    func accept(_ response: NativeAgentRuntimeRuntimeInitStatus.InitializeResponseSnapshot?, for agent: AgentProviderKind) {
        guard agent == .claudeCode, let response,
              let modelsJSON = response.modelsJSON, let reportedAt = response.modelsReportedAt
        else { return }
        accept(modelsJSON: modelsJSON, reportedAt: reportedAt)
    }

    /// A session replays its original initialize snapshot on later tool and status updates, so a
    /// report that isn't newer than the last accepted one is ignored. A newer report counts even
    /// when its content is identical, so an older process can't roll the list back afterwards.
    @MainActor
    func accept(modelsJSON: String, reportedAt: ContinuousClock.Instant) {
        if let lastReport, reportedAt <= lastReport {
            return
        }
        guard let list = ClaudeCompatiblePluginNativeModelList(modelsJSON: modelsJSON) else { return }
        let firstReport = lastReport == nil
        lastReport = reportedAt
        let next = ClaudeDiscoveredModels(list)
        let previous = lock.withLock {
            let previous = loadedLocked()
            loaded = next
            return previous
        }
        // Saving and sending can both reach code that reads this store again, possibly accepting a
        // newer report, so neither runs under the lock and each checks this report is still the latest.
        // The save compares with what is stored, not the cached value, because a nested accept of the
        // same list sees the cache already updated and would skip a save the outer call still owes.
        if firstReport || previous != next, lastReport == reportedAt {
            changeSubject.send()
        }
        if lastReport == reportedAt, defaults.string(forKey: Self.storageKey) != list.storageJSON {
            defaults.set(list.storageJSON, forKey: Self.storageKey)
        }
    }

    private func loadedLocked() -> ClaudeDiscoveredModels {
        if let loaded {
            return loaded
        }
        // The CLI may have changed since the previous launch. A stale list must not block the first run.
        let models = defaults.string(forKey: Self.storageKey)
            .flatMap(ClaudeCompatiblePluginNativeModelList.init(modelsJSON:))
            .map { ClaudeDiscoveredModels($0, namesOnly: true) } ?? ClaudeDiscoveredModels()
        loaded = models
        return models
    }
}
