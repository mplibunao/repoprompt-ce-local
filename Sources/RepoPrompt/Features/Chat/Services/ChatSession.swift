import Foundation
import RepoPromptDomainRuntime

enum ChatSessionError: Error {
    case emptySession
    case invalidFilename(String)
    case decodingFailed(DecodingError)
    case loadFailed(Error)

    var localizedDescription: String {
        switch self {
        case .emptySession:
            "Cannot save an empty chat session"
        case let .invalidFilename(name):
            "Invalid chat session filename: \(name)"
        case let .decodingFailed(error):
            "Failed to decode chat session: \(error.localizedDescription)"
        case let .loadFailed(error):
            "Failed to load chat session: \(error.localizedDescription)"
        }
    }
}

/// The group this chat belongs to. A group is one conversation held with several models, and each
/// model's part of it is a lane with its own chat. Every lane stores the same ordered list, primary first.
struct OracleGroupMembership: Codable, Equatable {
    struct Member: Codable, Equatable {
        let chatID: UUID
        let modelRaw: String
    }

    let groupID: UUID
    let members: [Member]
}

/// How this lane's latest group request ended. `nil` until that request settles.
struct OracleLaneOutcome: Codable, Equatable {
    enum Status: String, Codable {
        case completed, failed, cancelled

        /// A status added by a later build reads as `failed`, so the chat stays readable after a rollback.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .failed
        }
    }

    /// The same for every lane of one request.
    let turnID: UUID
    let status: Status
    let message: String?
    /// The message in this chat with the answer, partial text or error.
    let answerMessageID: UUID?
}

struct ChatSession: Codable, Identifiable, Equatable {
    let id: UUID
    var workspaceID: UUID?
    var composeTabID: UUID?
    var agentModeSessionID: UUID?
    var agentModeRunID: UUID?
    var name: String
    var savedAt: Date
    var fileURL: URL?
    var messages: [StoredMessage]
    /// Set on a chat listed without its messages, and on a row that changed during its save. A new message doesn't clear it.
    /// If the file is gone, a save uses it to recognize a chat that was never loaded, so a full decode leaves it nil.
    var messageCount: Int?
    var selectedFilePaths: [String]
    var selectedPromptIDs: [UUID]

    /// NEW: The user's selected AI model at the time of saving.
    var preferredAIModel: String?

    /// NEW: The selected Chat Preset for this session
    var selectedChatPresetID: UUID?

    /// Human-readable short identifier combining name slug and UUID prefix
    var shortID: String

    var oracleGroup: OracleGroupMembership?
    var oracleLaneOutcome: OracleLaneOutcome?
    var fileRecord = ChatFileRecord()

    /// Creates a short ID from name and UUID
    static func makeShortID(name: String, uuid: UUID) -> String {
        let slug = name.slugify(maxLength: 24)
        let uuidPrefix = uuid.uuidString.prefix(6)
        return "\(slug)-\(uuidPrefix)"
    }

    init(
        id: UUID = UUID(),
        workspaceID: UUID? = nil,
        composeTabID: UUID? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        name: String = "Untitled",
        savedAt: Date = Date(),
        fileURL: URL? = nil,
        messages: [StoredMessage] = [],
        selectedFilePaths: [String] = [],
        selectedPromptIDs: [UUID] = [],
        // NEW:
        preferredAIModel: String? = nil,
        selectedChatPresetID: UUID? = nil,
        messageCount: Int? = nil,
        shortID: String? = nil,
        oracleGroup: OracleGroupMembership? = nil,
        oracleLaneOutcome: OracleLaneOutcome? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.composeTabID = composeTabID
        self.agentModeSessionID = agentModeSessionID
        self.agentModeRunID = agentModeRunID
        self.name = name
        self.savedAt = savedAt
        self.fileURL = fileURL
        self.messages = messages
        self.messageCount = messageCount
        self.selectedFilePaths = selectedFilePaths
        self.selectedPromptIDs = selectedPromptIDs
        self.preferredAIModel = preferredAIModel
        self.selectedChatPresetID = selectedChatPresetID
        self.shortID = shortID ?? Self.makeShortID(name: name, uuid: id)
        self.oracleGroup = oracleGroup
        self.oracleLaneOutcome = oracleLaneOutcome
    }

    enum CodingKeys: String, CodingKey {
        case id
        case workspaceID
        case composeTabID
        case agentModeSessionID
        case agentModeRunID
        case name
        case savedAt
        case fileURL
        case messages
        case messageCount
        case selectedFilePaths
        case selectedPromptIDs
        case preferredAIModel // NEW
        case selectedChatPresetID // NEW
        case shortID
        case oracleGroup
        case oracleLaneOutcome
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(UUID.self, forKey: .id)
        workspaceID = try container.decodeIfPresent(UUID.self, forKey: .workspaceID)
        composeTabID = try container.decodeIfPresent(UUID.self, forKey: .composeTabID)
        agentModeSessionID = try container.decodeIfPresent(UUID.self, forKey: .agentModeSessionID)
        agentModeRunID = try container.decodeIfPresent(UUID.self, forKey: .agentModeRunID)
        name = try container.decode(String.self, forKey: .name)
        savedAt = try container.decode(Date.self, forKey: .savedAt)
        fileURL = try container.decodeIfPresent(URL.self, forKey: .fileURL)
        messages = try container.decode([StoredMessage].self, forKey: .messages)
        selectedFilePaths = try container.decodeIfPresent([String].self, forKey: .selectedFilePaths) ?? []
        selectedPromptIDs = try container.decodeIfPresent([UUID].self, forKey: .selectedPromptIDs) ?? []
        preferredAIModel = try container.decodeIfPresent(String.self, forKey: .preferredAIModel)
        selectedChatPresetID = try container.decodeIfPresent(UUID.self, forKey: .selectedChatPresetID)
        oracleGroup = try container.decodeIfPresent(OracleGroupMembership.self, forKey: .oracleGroup)
        oracleLaneOutcome = try container.decodeIfPresent(OracleLaneOutcome.self, forKey: .oracleLaneOutcome)

        // Handle backward compatibility for shortID
        if let decodedShortID = try container.decodeIfPresent(String.self, forKey: .shortID) {
            shortID = decodedShortID
        } else {
            // Generate shortID for sessions that don't have one
            shortID = Self.makeShortID(name: name, uuid: id)
        }
    }

    /// Coalesces whitespace and falls back to "Untitled Chat" when empty.
    static func validatedName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = trimmed
            .replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression
            )
        return collapsed.isEmpty ? "Untitled Chat" : collapsed
    }
}

extension ChatSession {
    /// Message count for UI and sorting when `messages` may be unloaded.
    var effectiveMessageCount: Int {
        messages.isEmpty ? messageCount ?? 0 : messages.count
    }

    var hasMessages: Bool {
        effectiveMessageCount > 0
    }

    /// Returns true if this session is a lightweight stub (messages unloaded).
    /// A stub has empty messages but retains messageCount for UI display.
    var isListStub: Bool {
        messages.isEmpty &&
            messageCount != nil
    }

    var validOracleGroup: OracleGroupMembership? {
        guard let group = oracleGroup, OracleRosterContract.groupLaneCounts.contains(group.members.count) else { return nil }
        let ids = Set(group.members.map(\.chatID))
        return ids.count == group.members.count && ids.contains(id) ? group : nil
    }

    func sharesOracleGroup(with anchor: ChatSession) -> Bool {
        guard let group = validOracleGroup, group == anchor.oracleGroup else { return false }
        return workspaceID == anchor.workspaceID && composeTabID == anchor.composeTabID
            && agentModeSessionID == anchor.agentModeSessionID && agentModeRunID == anchor.agentModeRunID
    }

    /// Returns a lightweight copy suitable for session lists (drops heavy payloads).
    func listStub() -> ChatSession {
        var copy = self
        copy.messageCount = effectiveMessageCount
        copy.messages = []
        return copy
    }
}
