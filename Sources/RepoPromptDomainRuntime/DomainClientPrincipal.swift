import Foundation

package enum DomainClientPrincipalKind: String, Codable, CaseIterable, Sendable {
    case appProxy = "app_proxy"
    case directStdio = "direct_stdio"
    case runScoped = "run_scoped"
    case ttyAdministrator = "tty_administrator"
}

package enum DomainClientPrincipalAssurance: String, Codable, CaseIterable, Sendable {
    case displayNameOnly = "display_name_only"
    case verifiedProcess = "verified_process"
    case hostLaunchToken = "host_launch_token"
    case localTTY = "local_tty"
}

/// Why a kernel-observed peer failed verification. Explains a denial; never grants authority.
package enum DomainClientPrincipalVerificationFailure: String, Codable, Sendable {
    /// The peer is running an executable that no longer exists on disk, as when an app update
    /// deletes the old bundle of a helper that is still running.
    case executableMissing = "executable_missing"
}

package struct DomainClientPrincipal: Codable, Hashable, Sendable {
    package let principalID: UUID
    package let stableKey: String?
    package let displayName: String
    package let kind: DomainClientPrincipalKind
    package let assurance: DomainClientPrincipalAssurance
    /// Kernel-observed process identifier eligible for verified-process assurance.
    package let processID: Int32?
    /// Client-declared handshake metadata. Never grants authority.
    package let claimedProcessID: Int32?
    package let runID: UUID?
    package let provider: String?
    /// Kernel-derived executable identity. Display names and provider labels are never grant authority.
    package let verifiedIdentityFingerprint: String?
    /// Why `processID` failed verification, when known. Explains denials; never grants authority.
    package let verificationFailure: DomainClientPrincipalVerificationFailure?

    package init(
        principalID: UUID,
        stableKey: String?,
        displayName: String,
        kind: DomainClientPrincipalKind,
        assurance: DomainClientPrincipalAssurance,
        processID: Int32?,
        runID: UUID?,
        provider: String?,
        verifiedIdentityFingerprint: String? = nil,
        claimedProcessID: Int32? = nil,
        verificationFailure: DomainClientPrincipalVerificationFailure? = nil
    ) {
        self.principalID = principalID
        self.stableKey = stableKey
        self.displayName = displayName
        self.kind = kind
        self.assurance = assurance
        self.processID = processID
        self.claimedProcessID = claimedProcessID
        self.runID = runID
        self.provider = provider
        self.verifiedIdentityFingerprint = verifiedIdentityFingerprint
        self.verificationFailure = verificationFailure
    }
}

package struct DomainToolInvocationSecurityContext: Hashable, Sendable {
    /// What the runtime found for the connection's workspace and tab before the call.
    package enum Routing: Hashable, Sendable {
        /// The bound workspace and tab were found.
        case resolved
        /// The connection's live registration has no binding.
        case unbound
        /// Anything else: an outdated or missing registration, or a missing workspace, tab or folder.
        case unresolved
    }

    /// Authoritative server-owned durable request namespace. Public operation_id remains correlation-only.
    package static func durableMutationRequestKey(
        connectionID: UUID,
        connectionGeneration: UInt64,
        invocationID: UUID
    ) -> String {
        [
            "v1",
            connectionID.uuidString.lowercased(),
            String(connectionGeneration),
            invocationID.uuidString.lowercased()
        ].joined(separator: ":")
    }

    package let principal: DomainClientPrincipal
    package let connectionID: UUID
    package let connectionGeneration: UInt64
    package let invocationID: UUID
    /// Server-owned request identity used for journal dedupe. Public operation_id remains correlation-only.
    package private(set) var mutationRequestKey: String
    package let runtimeID: UUID
    package let runtimeGeneration: UInt64
    package let workspaceID: UUID?
    package let workspaceRevision: UInt64?
    package let authorizedCanonicalRoots: Set<String>
    package let routing: Routing
    package let ephemeralGrantedToolNames: Set<String>
    /// Exact `tool.action` grants for invocation classes whose safe defaults are narrower than a whole tool.
    package let ephemeralGrantedOperations: Set<String>

    package init(
        principal: DomainClientPrincipal,
        connectionID: UUID,
        connectionGeneration: UInt64,
        invocationID: UUID,
        runtimeID: UUID,
        runtimeGeneration: UInt64,
        workspaceID: UUID? = nil,
        workspaceRevision: UInt64? = nil,
        authorizedCanonicalRoots: Set<String> = [],
        routing: Routing = .resolved,
        ephemeralGrantedToolNames: Set<String>,
        ephemeralGrantedOperations: Set<String> = []
    ) {
        self.principal = principal
        self.connectionID = connectionID
        self.connectionGeneration = connectionGeneration
        self.invocationID = invocationID
        self.mutationRequestKey = Self.durableMutationRequestKey(
            connectionID: connectionID,
            connectionGeneration: connectionGeneration,
            invocationID: invocationID
        )
        self.runtimeID = runtimeID
        self.runtimeGeneration = runtimeGeneration
        self.workspaceID = workspaceID
        self.workspaceRevision = workspaceRevision
        self.authorizedCanonicalRoots = authorizedCanonicalRoots
        self.routing = routing
        self.ephemeralGrantedToolNames = ephemeralGrantedToolNames
        self.ephemeralGrantedOperations = ephemeralGrantedOperations
    }

    #if DEBUG
        /// Journal-unit-test escape hatch. Production/package callers cannot replace authoritative request identity.
        internal mutating func overrideMutationRequestKeyForTesting(_ mutationRequestKey: String) {
            self.mutationRequestKey = mutationRequestKey
        }
    #endif
}

package enum MCPDomainInvocationSecurityContext {
    @TaskLocal package static var current: DomainToolInvocationSecurityContext?
}
