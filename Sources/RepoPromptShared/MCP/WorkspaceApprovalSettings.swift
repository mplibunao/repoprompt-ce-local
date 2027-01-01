import Foundation

/// The type of workspace operation requiring approval.
public enum WorkspaceApprovalOperation: String, Codable, Hashable, Sendable, CaseIterable {
    case createWorkspace = "create_workspace"
    case deleteWorkspace = "delete_workspace"
    case addFolder = "add_folder"
    case removeFolder = "remove_folder"

    /// Human-readable operation name for display.
    public var displayName: String {
        switch self {
        case .createWorkspace: "Create Workspace"
        case .deleteWorkspace: "Delete Workspace"
        case .addFolder: "Add Folder"
        case .removeFolder: "Remove Folder"
        }
    }
}

/// Per-client auto-approval policy for workspace operations.
public struct WorkspaceApprovalClientPolicy: Codable, Hashable, Sendable, Identifiable {
    public var id: String {
        clientID
    }

    public let clientID: String
    public var allowedOperations: Set<WorkspaceApprovalOperation>
    public var createdAt: Date
    public var lastUsedAt: Date?

    public init(clientID: String, allowedOperations: Set<WorkspaceApprovalOperation> = []) {
        self.clientID = clientID
        self.allowedOperations = allowedOperations
        createdAt = Date()
        lastUsedAt = nil
    }

    /// Check if an operation is allowed for this client.
    public func allows(_ operation: WorkspaceApprovalOperation) -> Bool {
        allowedOperations.contains(operation)
    }

    /// Equality and the hash leave out the dates on purpose.
    public static func == (lhs: WorkspaceApprovalClientPolicy, rhs: WorkspaceApprovalClientPolicy) -> Bool {
        lhs.clientID == rhs.clientID && lhs.allowedOperations == rhs.allowedOperations
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(clientID)
        hasher.combine(allowedOperations)
    }
}

/// Global settings for workspace operation approvals. The app saves them as JSON in its preferences, and a headless
/// server that shares the app's profile reads them there.
public struct WorkspaceApprovalSettings: Codable, Sendable {
    /// The key in the app's preferences.
    public static let preferencesKey = "workspace.approvalSettings"
    /// The label of the switch for `autoApproveAll`.
    public static let approveAllLabel = "Auto-approve All Operations"

    /// When true, all workspace operations from all clients are auto-approved.
    public var autoApproveAll: Bool

    /// Per-operation global auto-approve settings.
    public var autoApproveOperations: Set<WorkspaceApprovalOperation>

    /// Per-client policies.
    public var clientPolicies: [String: WorkspaceApprovalClientPolicy]

    public init(
        autoApproveAll: Bool = false,
        autoApproveOperations: Set<WorkspaceApprovalOperation> = [],
        clientPolicies: [String: WorkspaceApprovalClientPolicy] = [:]
    ) {
        self.autoApproveAll = autoApproveAll
        self.autoApproveOperations = autoApproveOperations
        self.clientPolicies = clientPolicies
    }

    /// Whether the switches approve an operation for every client. Trusted clients aren't considered.
    public func autoApproves(_ operation: WorkspaceApprovalOperation) -> Bool {
        autoApproveAll || autoApproveOperations.contains(operation)
    }
}
