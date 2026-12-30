import Foundation
import OSLog

struct WorkspaceRootSetKey: Hashable {
    let normalizedPaths: [String]

    var isEmpty: Bool {
        normalizedPaths.isEmpty
    }

    init(paths: [String]) {
        var canonicalByLowercasedPath: [String: String] = [:]
        for rawPath in paths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let normalizedPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
            guard !normalizedPath.isEmpty else { continue }
            let lowercasedPath = normalizedPath.lowercased()
            if let existing = canonicalByLowercasedPath[lowercasedPath] {
                canonicalByLowercasedPath[lowercasedPath] = min(existing, normalizedPath)
            } else {
                canonicalByLowercasedPath[lowercasedPath] = normalizedPath
            }
        }
        normalizedPaths = canonicalByLowercasedPath.values.sorted {
            let lhsKey = $0.lowercased()
            let rhsKey = $1.lowercased()
            if lhsKey != rhsKey {
                return lhsKey < rhsKey
            }
            return $0 < $1
        }
    }

    static func == (lhs: WorkspaceRootSetKey, rhs: WorkspaceRootSetKey) -> Bool {
        lhs.normalizedPaths.map { $0.lowercased() } == rhs.normalizedPaths.map { $0.lowercased() }
    }

    func hash(into hasher: inout Hasher) {
        for path in normalizedPaths {
            hasher.combine(path.lowercased())
        }
    }
}

struct WorkspaceDuplicateGroupSummary: Identifiable, Equatable {
    struct DuplicateWorkspaceRow: Identifiable, Equatable {
        let id: Int
        let workspaceID: UUID
        let name: String
        let windowIDs: [Int]
    }

    let id: String
    let normalizedRepoPaths: [String]
    let canonicalWorkspaceID: UUID
    let canonicalWorkspaceName: String
    let duplicateWorkspaceIDs: [UUID]
    let duplicateWorkspaceNames: [String]
    let windowIDsByWorkspaceID: [UUID: [Int]]

    /// A value snapshot for display. Ordinal IDs keep repeated recovered workspace IDs distinct.
    var duplicateWorkspaceRows: [DuplicateWorkspaceRow] {
        zip(duplicateWorkspaceIDs, duplicateWorkspaceNames).enumerated().map { entry in
            let (workspaceID, name) = entry.element
            return DuplicateWorkspaceRow(
                id: entry.offset,
                workspaceID: workspaceID,
                name: name,
                windowIDs: windowIDsByWorkspaceID[workspaceID] ?? []
            )
        }
    }
}

struct WorkspaceDuplicateCleanupSkippedItem: Equatable {
    let workspaceID: UUID
    let workspaceName: String
    let windowID: Int?
    let reason: String
}

struct WorkspaceDuplicateCleanupResult: Equatable {
    let groupsDetected: Int
    let groupsConsolidated: Int
    let reassignedWindowIDs: [Int]
    let retiredWorkspaceIDs: [UUID]
    let skipped: [WorkspaceDuplicateCleanupSkippedItem]
    let backupURL: URL?
}

struct WorkspaceDuplicateCleanupBackup: Codable {
    struct BackupGroup: Codable {
        let canonicalBeforeMerge: WorkspaceModel
        let duplicatesBeforeDelete: [WorkspaceModel]
    }

    let createdAt: Date
    let groups: [BackupGroup]
}

/// A single preset capturing which files/folders/prompts are included.
struct WorkspacePreset: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String

    var capturesFileSelection: Bool
    var capturesFileTreeExpansion: Bool
    var capturesSelectedPrompts: Bool

    var selectedFilePaths: [String]
    var expandedFolders: [String]
    var selectedPromptIDs: [UUID]

    var lastUpdated: Date

    /// Default init used by code
    init(
        id: UUID = UUID(),
        name: String,
        capturesFileSelection: Bool = true,
        capturesFileTreeExpansion: Bool = true,
        capturesSelectedPrompts: Bool = true,
        selectedFilePaths: [String] = [],
        expandedFolders: [String] = [],
        selectedPromptIDs: [UUID] = [],
        lastUpdated: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.capturesFileSelection = capturesFileSelection
        self.capturesFileTreeExpansion = capturesFileTreeExpansion
        self.capturesSelectedPrompts = capturesSelectedPrompts
        self.selectedFilePaths = selectedFilePaths
        self.expandedFolders = expandedFolders
        self.selectedPromptIDs = selectedPromptIDs
        self.lastUpdated = lastUpdated
    }

    /// Partial decoding approach to skip errors for mismatch or missing fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? WorkspaceDecodeSynthesis.mark(UUID())
        name = (try? c.decode(String.self, forKey: .name)) ?? "Unnamed Preset"
        capturesFileSelection = (try? c.decode(Bool.self, forKey: .capturesFileSelection)) ?? true
        capturesFileTreeExpansion = (try? c.decode(Bool.self, forKey: .capturesFileTreeExpansion)) ?? true
        capturesSelectedPrompts = (try? c.decode(Bool.self, forKey: .capturesSelectedPrompts)) ?? true
        selectedFilePaths = (try? c.decode([String].self, forKey: .selectedFilePaths)) ?? []
        expandedFolders = (try? c.decode([String].self, forKey: .expandedFolders)) ?? []
        selectedPromptIDs = (try? c.decode([UUID].self, forKey: .selectedPromptIDs)) ?? []
        lastUpdated = (try? c.decode(Date.self, forKey: .lastUpdated)) ?? WorkspaceDecodeSynthesis.mark(Date())
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case capturesFileSelection
        case capturesFileTreeExpansion
        case capturesSelectedPrompts
        case selectedFilePaths
        case expandedFolders
        case selectedPromptIDs
        case lastUpdated
    }
}

struct StoredSelection: Codable, Equatable, Hashable {
    let selectedPaths: [String]
    let manualCodemapPaths: [String]
    let slices: [String: [LineRange]]
    let codemapAutoEnabled: Bool

    init(
        selectedPaths: [String] = [],
        manualCodemapPaths: [String] = [],
        slices: [String: [LineRange]] = [:],
        codemapAutoEnabled: Bool = true
    ) {
        self.selectedPaths = selectedPaths
        self.manualCodemapPaths = manualCodemapPaths
        self.slices = slices
        self.codemapAutoEnabled = codemapAutoEnabled
    }

    /// Whether both select the same, in whatever order.
    func isEquivalent(to other: StoredSelection) -> Bool {
        Set(selectedPaths) == Set(other.selectedPaths) && Set(manualCodemapPaths) == Set(other.manualCodemapPaths)
            && slices == other.slices && codemapAutoEnabled == other.codemapAutoEnabled
    }

    /// The selection without the files in `folder`.
    func leavingOut(filesIn folder: URL) -> StoredSelection {
        let root = StandardizedPath.absolute(folder.path)
        let isKept = { (path: String) in !StandardizedPath.isDescendant(StandardizedPath.absolute(path), of: root) }
        return StoredSelection(
            selectedPaths: selectedPaths.filter(isKept), manualCodemapPaths: manualCodemapPaths,
            slices: slices.filter { isKept($0.key) }, codemapAutoEnabled: codemapAutoEnabled
        )
    }

    var isEmptyForSelectedFileTree: Bool {
        selectedPaths.isEmpty && manualCodemapPaths.isEmpty && slices.isEmpty
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            selectedPaths: container.decodeIfPresent([String].self, forKey: .selectedPaths) ?? [],
            manualCodemapPaths: container.decodeIfPresent([String].self, forKey: .manualCodemapPaths) ?? [],
            slices: container.decodeIfPresent([String: [LineRange]].self, forKey: .slices) ?? [:],
            codemapAutoEnabled: container.decodeIfPresent(Bool.self, forKey: .codemapAutoEnabled) ?? true
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(selectedPaths, forKey: .selectedPaths)
        try container.encode(manualCodemapPaths, forKey: .manualCodemapPaths)
        try container.encode([String](), forKey: .autoCodemapPaths)
        try container.encode(slices, forKey: .slices)
        try container.encode(codemapAutoEnabled, forKey: .codemapAutoEnabled)
    }

    private enum CodingKeys: String, CodingKey {
        case selectedPaths
        case manualCodemapPaths
        case autoCodemapPaths
        case slices
        case codemapAutoEnabled
    }
}

/// Records when workspace decoding synthesized values that are not a pure
/// function of the input bytes — `UUID()`/`Date()` fallbacks in the custom
/// decoders, and `normalizeComposeTabInvariants` creating a tab. Results that
/// synthesized values must not be memoized by the digest-keyed decode cache:
/// two distinct documents with identical minimal bytes previously received
/// independent identities, and must continue to.
enum WorkspaceDecodeSynthesis {
    /// Bound by `decodeWorkspace` for the duration of one decode; decodes
    /// outside that scope (other JSONDecoder call sites) leave it nil and
    /// `mark` is a no-op for them. Safe under `@unchecked Sendable` because
    /// each decode binds a fresh recorder and uses it only within that one
    /// synchronous call — adding detached/concurrent work inside the bound
    /// scope would require revisiting this.
    final class Recorder: @unchecked Sendable {
        var occurred = false
    }

    @TaskLocal static var recorder: Recorder?

    /// Marks the enclosing scoped decode as having synthesized a value, then
    /// returns the value. Use at every `UUID()`/`Date()` decode fallback.
    static func mark<T>(_ value: @autoclosure () -> T) -> T {
        recorder?.occurred = true
        return value()
    }
}

/// Per-tab overrides for Context Builder (prompt overrides only for now)
struct ContextBuilderOverrides: Codable, Equatable {
    var useOverridePrompt: Bool
    var overridePromptText: String

    init(useOverridePrompt: Bool = false, overridePromptText: String = "") {
        self.useOverridePrompt = useOverridePrompt
        self.overridePromptText = overridePromptText
    }
}

struct ContextBuilderTabConfig: Codable, Equatable {
    var instructions: String = ""

    /// Selected follow-up type for analysis (plan/review/question)
    var followUpTypeRaw: String? = nil
    /// Selected Context Builder prompt IDs for this tab
    var selectedContextBuilderPromptIDs: [UUID] = []

    private enum CodingKeys: String, CodingKey {
        case instructions
        case followUpTypeRaw
        case selectedContextBuilderPromptIDs
    }

    init(
        instructions: String = "",
        followUpTypeRaw: String? = nil,
        selectedContextBuilderPromptIDs: [UUID] = []
    ) {
        self.instructions = instructions
        self.followUpTypeRaw = followUpTypeRaw
        self.selectedContextBuilderPromptIDs = selectedContextBuilderPromptIDs
    }
}

/// A stashed compose tab (stored for later retrieval)
struct StashedTab: Codable, Identifiable, Equatable {
    var id: UUID
    var tab: ComposeTabState
    var stashedAt: Date

    init(id: UUID = UUID(), tab: ComposeTabState, stashedAt: Date = Date()) {
        self.id = id
        self.tab = tab
        self.stashedAt = stashedAt
    }
}

/// Worktree bindings that a compose tab owns itself, for a tab with no Agent session. The tab's
/// ID owns the worktree projection, and the bindings don't change after the tab is created.
enum ComposeTabWorktreeScope: Codable, Equatable {
    /// Non-empty bindings owned by the tab.
    case bound([AgentSessionWorktreeBinding])
    /// A saved scope that couldn't be read. The tab must not fall back to the main checkout.
    case unavailable

    /// The binding state a lookup uses. An empty binding list is unreadable, not unscoped.
    var bindingState: AgentSessionWorktreeBindingState {
        guard case let .bound(bindings) = self, !bindings.isEmpty else { return .unavailable }
        return .hydrated(bindings)
    }

    /// Decodes the scope saved under `key`. A missing or `null` value is no scope. Any other value
    /// that doesn't decode is `.unavailable`, so it neither becomes an ordinary tab nor throws
    /// into the enclosing tab-array decoder, which would discard every tab in the workspace.
    static func decodeSaved<Key: CodingKey>(
        from container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) -> ComposeTabWorktreeScope? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else { return nil }
        return (try? container.decode(ComposeTabWorktreeScope.self, forKey: key)) ?? .unavailable
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self),
              let state = try? container.decode(String.self, forKey: .state)
        else {
            self = .unavailable
            return
        }
        if state == "bound",
           let bindings = try? container.decode([AgentSessionWorktreeBinding].self, forKey: .bindings),
           !bindings.isEmpty
        {
            self = .bound(bindings)
        } else {
            self = .unavailable
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .bound(bindings):
            try container.encode("bound", forKey: .state)
            try container.encode(bindings, forKey: .bindings)
        case .unavailable:
            try container.encode("unavailable", forKey: .state)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case state
        case bindings
    }
}

enum ComposeTabWorktreeScopeError: LocalizedError, Equatable {
    case agentAttachmentRefused

    var errorDescription: String? {
        switch self {
        case .agentAttachmentRefused:
            "This tab has a tab-owned worktree scope and can't start an Agent session; its scope was not changed. Start the Agent in a separate tab bound to this worktree: agent_run with worktree for the primary root, or for another root create a session, bind it with manage_worktree, then steer it."
        }
    }
}

/// A single Compose tab (auto-saved working state)
struct ComposeTabState: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var lastModified: Date
    var isPinned: Bool
    var activeChatSessionID: UUID?
    var activeAgentSessionID: UUID?
    /// The tab's own worktree bindings. A tab holds an Agent session or a scope, not both; a
    /// restored tab with both refuses worktree-scoped work.
    var worktreeScope: ComposeTabWorktreeScope?

    var selection: StoredSelection
    var expandedFolders: [String]

    var promptText: String
    var selectedMetaPromptIDs: [UUID]
    var activeSubView: FilesTab?
    var contextOverrides: ContextBuilderOverrides
    /// Active Context Builder tab config. Encodes/decodes under the legacy JSON key `discover`.
    var contextBuilder: ContextBuilderTabConfig

    /// Whether the app gives this name to a tab that nobody has named, so an automatic name may replace it:
    /// empty, a chat or session placeholder, or `T<number>`. Case and repeated whitespace don't matter.
    static func isDefaultName(_ name: String) -> Bool {
        let collapsed = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if placeholderNames.contains(collapsed.lowercased()) {
            return true
        }
        guard collapsed.count >= 2, collapsed.first == "T" || collapsed.first == "t" else { return false }
        return Int(collapsed.dropFirst()) != nil
    }

    private static let placeholderNames: Set<String> = [
        "", "new chat", "untitled chat", "untitled", "agent session", "new session"
    ]

    init(
        id: UUID = UUID(),
        name: String = "T1",
        lastModified: Date = Date(),
        isPinned: Bool = false,
        activeChatSessionID: UUID? = nil,
        activeAgentSessionID: UUID? = nil,
        worktreeScope: ComposeTabWorktreeScope? = nil,
        selection: StoredSelection = .init(),
        expandedFolders: [String] = [],
        promptText: String = "",
        selectedMetaPromptIDs: [UUID] = [],
        activeSubView: FilesTab? = nil,
        contextOverrides: ContextBuilderOverrides = .init(),
        contextBuilder: ContextBuilderTabConfig = .init()
    ) {
        self.id = id
        self.name = name
        self.lastModified = lastModified
        self.isPinned = isPinned
        self.activeChatSessionID = activeChatSessionID
        self.activeAgentSessionID = activeAgentSessionID
        self.worktreeScope = worktreeScope
        self.selection = selection
        self.expandedFolders = expandedFolders
        self.promptText = promptText
        self.selectedMetaPromptIDs = selectedMetaPromptIDs
        self.activeSubView = activeSubView
        self.contextOverrides = contextOverrides
        self.contextBuilder = contextBuilder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? WorkspaceDecodeSynthesis.mark(UUID())
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "T1"
        lastModified = try c.decodeIfPresent(Date.self, forKey: .lastModified) ?? WorkspaceDecodeSynthesis.mark(Date())
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        activeChatSessionID = try c.decodeIfPresent(UUID.self, forKey: .activeChatSessionID)
        activeAgentSessionID = try c.decodeIfPresent(UUID.self, forKey: .activeAgentSessionID)
        worktreeScope = ComposeTabWorktreeScope.decodeSaved(from: c, forKey: .worktreeScope)
        selection = (try? c.decodeIfPresent(StoredSelection.self, forKey: .selection)) ?? .init()
        expandedFolders = try c.decodeIfPresent([String].self, forKey: .expandedFolders) ?? []
        promptText = try c.decodeIfPresent(String.self, forKey: .promptText) ?? ""
        selectedMetaPromptIDs = try c.decodeIfPresent([UUID].self, forKey: .selectedMetaPromptIDs) ?? []
        activeSubView = try c.decodeIfPresent(FilesTab.self, forKey: .activeSubView)
        contextOverrides = try c.decodeIfPresent(ContextBuilderOverrides.self, forKey: .contextOverrides) ?? .init()
        contextBuilder = try c.decodeIfPresent(ContextBuilderTabConfig.self, forKey: .discover) ?? .init()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(lastModified, forKey: .lastModified)
        try c.encode(isPinned, forKey: .isPinned)
        try c.encodeIfPresent(activeChatSessionID, forKey: .activeChatSessionID)
        try c.encodeIfPresent(activeAgentSessionID, forKey: .activeAgentSessionID)
        try c.encodeIfPresent(worktreeScope, forKey: .worktreeScope)
        try c.encode(selection, forKey: .selection)
        try c.encode(expandedFolders, forKey: .expandedFolders)
        try c.encode(promptText, forKey: .promptText)
        try c.encode(selectedMetaPromptIDs, forKey: .selectedMetaPromptIDs)
        try c.encodeIfPresent(activeSubView, forKey: .activeSubView)
        try c.encode(contextOverrides, forKey: .contextOverrides)
        try c.encode(contextBuilder, forKey: .discover)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case lastModified
        case isPinned
        case activeChatSessionID
        case activeAgentSessionID
        case worktreeScope
        case selection
        case expandedFolders
        case promptText
        case selectedMetaPromptIDs
        case activeSubView
        case contextOverrides
        case discover
    }
}

/// A single workspace's data, describing a workspace: name, repo paths, presets, etc.
struct WorkspaceModel: Codable, Identifiable, Equatable {
    let id: UUID

    var schemaVersion: Int
    var dateModified: Date
    var customStoragePath: URL?

    var isSystemWorkspace: Bool
    var isHiddenInMenus: Bool
    /// The canonical workspace this recoverable duplicate was consolidated into.
    ///
    /// Distinct from `isHiddenInMenus`, which is a user-controlled visibility preference. A
    /// non-`nil` value retires this record from duplicate detection without deleting its unmerged
    /// sidecar data.
    var consolidatedIntoWorkspaceID: UUID?

    /// When true, the workspace is temporary and should not be persisted to disk
    var ephemeralFlag: Bool?

    var name: String
    var repoPaths: [String]

    var presets: [WorkspacePreset]
    var activePresetID: UUID?
    var lastUsed: Date

    // Optional custom fields
    var customPath: String?
    var currentPromptText: String?
    /// The last search query typed in the file-search panel (persisted per workspace)
    var lastSearchQuery: String?
    var selectedMetaPromptIDs: [UUID]

    // Copy and Chat Preset Fields
    var copyPresetId: UUID?
    var copyCustomizations: CopyCustomizations?
    var chatPresetId: UUID?

    // Compose tabs (auto-saved working contexts)
    var composeTabs: [ComposeTabState]
    var activeComposeTabID: UUID?

    /// Stashed tabs (stored for later retrieval)
    var stashedTabs: [StashedTab]

    /// Transient decode-time signal used by workspace loaders to persist current
    /// compose-tab invariant normalization once. Excluded from CodingKeys/Equatable.
    var normalizationRequiresSave: Bool

    private static let decodeLogger = Logger(subsystem: "com.repoprompt.workspace", category: "decode")
    private static var composeTabsDecodeWarningEmitted = false

    private static func logComposeTabsDecodeFailure(error: Error, workspaceID: UUID) {
        guard !composeTabsDecodeWarningEmitted else { return }
        composeTabsDecodeWarningEmitted = true
        let message = "Failed to decode composeTabs for workspace \(workspaceID.uuidString); falling back to empty array. Error: \(error.localizedDescription)"
        decodeLogger.error("\(message, privacy: .public)")
    }

    /// Default init used by code
    init(
        id: UUID = UUID(),
        schemaVersion: Int = 1,
        dateModified: Date = Date(),
        name: String,
        repoPaths: [String],
        presets: [WorkspacePreset] = [],
        activePresetID: UUID? = nil,
        lastUsed: Date = Date(),
        customPath: String? = nil,
        currentPromptText: String? = nil,
        lastSearchQuery: String? = nil,
        selectedMetaPromptIDs: [UUID] = [],
        isSystemWorkspace: Bool = false,
        customStoragePath: URL? = nil,
        ephemeralFlag: Bool? = nil,
        isHiddenInMenus: Bool = false,
        consolidatedIntoWorkspaceID: UUID? = nil,
        copyPresetId: UUID? = nil,
        copyCustomizations: CopyCustomizations? = nil,
        chatPresetId: UUID? = nil,
        composeTabs: [ComposeTabState] = [],
        activeComposeTabID: UUID? = nil,
        stashedTabs: [StashedTab] = []
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.dateModified = dateModified
        self.name = name
        self.repoPaths = repoPaths
        self.presets = presets
        self.activePresetID = activePresetID
        self.lastUsed = lastUsed
        self.customPath = customPath
        self.currentPromptText = currentPromptText
        self.selectedMetaPromptIDs = selectedMetaPromptIDs
        self.lastSearchQuery = lastSearchQuery
        self.isSystemWorkspace = isSystemWorkspace
        self.customStoragePath = customStoragePath
        self.ephemeralFlag = ephemeralFlag
        self.isHiddenInMenus = isHiddenInMenus
        self.consolidatedIntoWorkspaceID = consolidatedIntoWorkspaceID
        self.copyPresetId = copyPresetId
        self.copyCustomizations = copyCustomizations
        self.chatPresetId = chatPresetId
        self.composeTabs = composeTabs
        self.activeComposeTabID = activeComposeTabID
        self.stashedTabs = stashedTabs
        normalizationRequiresSave = false
        normalizeComposeTabInvariants()
        normalizationRequiresSave = false
    }

    /// **Partial decoding** to handle missing fields and type mismatches gracefully.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        id = (try? c.decode(UUID.self, forKey: .id)) ?? WorkspaceDecodeSynthesis.mark(UUID())
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        dateModified = (try? c.decode(Date.self, forKey: .dateModified)) ?? WorkspaceDecodeSynthesis.mark(Date())
        customStoragePath = (try? c.decode(URL.self, forKey: .customStoragePath))
        isSystemWorkspace = (try? c.decode(Bool.self, forKey: .isSystemWorkspace)) ?? false
        isHiddenInMenus = (try? c.decode(Bool.self, forKey: .isHiddenInMenus)) ?? false
        consolidatedIntoWorkspaceID = try? c.decodeIfPresent(UUID.self, forKey: .consolidatedIntoWorkspaceID)
        ephemeralFlag = (try? c.decode(Bool?.self, forKey: .ephemeralFlag)) ?? nil
        name = (try? c.decode(String.self, forKey: .name)) ?? "Untitled Workspace"
        repoPaths = (try? c.decode([String].self, forKey: .repoPaths)) ?? []
        presets = (try? c.decode([WorkspacePreset].self, forKey: .presets)) ?? []
        activePresetID = (try? c.decode(UUID.self, forKey: .activePresetID))
        lastUsed = (try? c.decode(Date.self, forKey: .lastUsed)) ?? WorkspaceDecodeSynthesis.mark(Date())
        customPath = (try? c.decode(String.self, forKey: .customPath))
        currentPromptText = (try? c.decode(String.self, forKey: .currentPromptText))
        lastSearchQuery = (try? c.decode(String.self, forKey: .lastSearchQuery))
        selectedMetaPromptIDs = (try? c.decode([UUID].self, forKey: .selectedMetaPromptIDs)) ?? []
        copyPresetId = (try? c.decode(UUID.self, forKey: .copyPresetId))
        copyCustomizations = (try? c.decode(CopyCustomizations.self, forKey: .copyCustomizations))
        chatPresetId = (try? c.decode(UUID.self, forKey: .chatPresetId))
        do {
            composeTabs = try c.decodeIfPresent([ComposeTabState].self, forKey: .composeTabs) ?? []
        } catch {
            Self.logComposeTabsDecodeFailure(error: error, workspaceID: id)
            composeTabs = []
        }
        activeComposeTabID = (try? c.decode(UUID.self, forKey: .activeComposeTabID))
        stashedTabs = (try? c.decode([StashedTab].self, forKey: .stashedTabs)) ?? []
        normalizationRequiresSave = false
        normalizeComposeTabInvariants()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(dateModified, forKey: .dateModified)
        try c.encodeIfPresent(customStoragePath, forKey: .customStoragePath)
        try c.encode(isSystemWorkspace, forKey: .isSystemWorkspace)
        try c.encode(isHiddenInMenus, forKey: .isHiddenInMenus)
        try c.encodeIfPresent(consolidatedIntoWorkspaceID, forKey: .consolidatedIntoWorkspaceID)
        try c.encode(name, forKey: .name)
        try c.encode(repoPaths, forKey: .repoPaths)
        try c.encode(presets, forKey: .presets)
        try c.encodeIfPresent(activePresetID, forKey: .activePresetID)
        try c.encode(lastUsed, forKey: .lastUsed)
        try c.encodeIfPresent(customPath, forKey: .customPath)
        try c.encodeIfPresent(currentPromptText, forKey: .currentPromptText)
        try c.encodeIfPresent(lastSearchQuery, forKey: .lastSearchQuery)
        try c.encode(selectedMetaPromptIDs, forKey: .selectedMetaPromptIDs)
        try c.encodeIfPresent(ephemeralFlag, forKey: .ephemeralFlag)
        try c.encodeIfPresent(copyPresetId, forKey: .copyPresetId)
        try c.encodeIfPresent(copyCustomizations, forKey: .copyCustomizations)
        try c.encodeIfPresent(chatPresetId, forKey: .chatPresetId)
        try c.encode(composeTabs, forKey: .composeTabs)
        try c.encodeIfPresent(activeComposeTabID, forKey: .activeComposeTabID)
        try c.encode(stashedTabs, forKey: .stashedTabs)
    }

    static func == (lhs: WorkspaceModel, rhs: WorkspaceModel) -> Bool {
        lhs.id == rhs.id &&
            lhs.schemaVersion == rhs.schemaVersion &&
            lhs.dateModified == rhs.dateModified &&
            lhs.name == rhs.name &&
            lhs.repoPaths == rhs.repoPaths &&
            lhs.presets == rhs.presets &&
            lhs.activePresetID == rhs.activePresetID &&
            lhs.lastUsed == rhs.lastUsed &&
            lhs.customPath == rhs.customPath &&
            lhs.currentPromptText == rhs.currentPromptText &&
            lhs.lastSearchQuery == rhs.lastSearchQuery &&
            lhs.selectedMetaPromptIDs == rhs.selectedMetaPromptIDs &&
            lhs.isHiddenInMenus == rhs.isHiddenInMenus &&
            lhs.consolidatedIntoWorkspaceID == rhs.consolidatedIntoWorkspaceID &&
            lhs.isSystemWorkspace == rhs.isSystemWorkspace &&
            lhs.customStoragePath == rhs.customStoragePath &&
            lhs.ephemeralFlag == rhs.ephemeralFlag &&
            lhs.copyPresetId == rhs.copyPresetId &&
            lhs.copyCustomizations == rhs.copyCustomizations &&
            lhs.chatPresetId == rhs.chatPresetId &&
            lhs.composeTabs == rhs.composeTabs &&
            lhs.activeComposeTabID == rhs.activeComposeTabID &&
            lhs.stashedTabs == rhs.stashedTabs
    }

    enum CodingKeys: String, CodingKey {
        case id
        case schemaVersion
        case dateModified
        case customStoragePath
        case isSystemWorkspace
        case isHiddenInMenus
        case consolidatedIntoWorkspaceID
        case name
        case repoPaths
        case presets
        case activePresetID
        case lastUsed
        case customPath
        case currentPromptText
        case lastSearchQuery
        case selectedMetaPromptIDs
        case ephemeralFlag
        case copyPresetId
        case copyCustomizations
        case chatPresetId
        case composeTabs
        case activeComposeTabID
        case stashedTabs
    }
}

extension WorkspaceModel {
    /// Indicates whether this workspace should not be persisted to disk
    var isEphemeral: Bool {
        get { ephemeralFlag ?? false }
        set { ephemeralFlag = newValue }
    }

    @discardableResult
    mutating func normalizeComposeTabInvariants() -> Bool {
        var mutated = false

        if composeTabs.isEmpty {
            // The memberwise init defaults synthesize a fresh id and timestamp.
            WorkspaceDecodeSynthesis.mark(())
            let tab = ComposeTabState(
                name: "T1",
                promptText: currentPromptText ?? "",
                selectedMetaPromptIDs: selectedMetaPromptIDs,
                activeSubView: nil // nil = use CE default files tab
            )
            composeTabs = [tab]
            activeComposeTabID = tab.id
            mutated = true
        }

        let activeTabIDs = Set(composeTabs.map(\.id))
        if activeComposeTabID.map({ !activeTabIDs.contains($0) }) ?? true {
            activeComposeTabID = composeTabs.first?.id
            mutated = true
        }

        let originalCount = stashedTabs.count
        stashedTabs.removeAll { activeTabIDs.contains($0.tab.id) }
        if stashedTabs.count != originalCount {
            mutated = true
        }

        if mutated {
            normalizationRequiresSave = true
        }
        return mutated
    }
}
