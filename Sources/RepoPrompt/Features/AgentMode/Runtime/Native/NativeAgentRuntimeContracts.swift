import Foundation

/// Core Agent Mode contract for native CLI runtimes that keep an interactive
/// process/session alive across turns.
///
/// This is an app-internal contract, not the future external plugin API. It can
/// use core app models (`AIStreamResult`, `AgentApprovalRequest`, and
/// `AgentApprovalDecision`) because adapters/bridges are expected to translate
/// plugin-owned DTOs before events reach Agent Mode.
protocol NativeAgentRuntimeControlling: Actor {
    var hasActiveSession: Bool { get async }
    var hasTurnInFlight: Bool { get async }
    /// How the running process takes a message while it's answering another one.
    var steeringSupport: NativeAgentRuntimeSteeringSupport { get async }
    var events: AsyncStream<NativeAgentRuntimeEvent> { get async }
    /// The current event stream and its generation, read together. A runtime that replaces its
    /// stream gives the replacement a new generation; finishing a stream doesn't change it.
    var eventStreamSnapshot: (generation: UInt64, stream: AsyncStream<NativeAgentRuntimeEvent>) { get async }

    func ensureEventsStreamReady() async
    func resetEventsStreamForNewRun() async
    func startOrResume(
        existingSessionID: String?,
        model: String?,
        effortLevel: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride: String?
    ) async throws -> NativeAgentRuntimeSessionRef
    func currentSessionRef() async -> NativeAgentRuntimeSessionRef
    func applyModelAndEffort(model: String?, effortLevel: NativeAgentRuntimeEffortLevel?) async throws
    /// Sends the model and effort only when they resolve to settings other than the ones the
    /// process was last sent. Returns whether it sent them.
    @discardableResult
    func reconcileModelAndEffort(model: String?, effortLevel: NativeAgentRuntimeEffortLevel?) async throws -> Bool
    /// Writes a message and registers its input ID before the call returns. A cancelled caller
    /// throws `.cancelledBeforeWrite`, a process that isn't running throws `.processNotRunning`, and
    /// on a running one a `.duringReply` delivery that `steeringSupport` doesn't allow throws
    /// `.steeringDuringReplyUnsupported`. None of them writes anything.
    func sendUserMessage(_ text: String, delivery: NativeAgentRuntimeMessageDelivery) async throws -> UUID
    /// Sends a reasoned interrupt request to the provider runtime.
    /// - Parameter reason: "interrupt" for steering (graceful), "cancel" for forceful stop.
    func interruptTurn(reason: String) async -> NativeAgentRuntimeInterruptOutcome
    func cleanupConversation(_ handle: ProviderConversationCleanupHandle, action: ProviderConversationCleanupAction) async -> ProviderConversationCleanupOutcome
    func shutdown() async
    func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) async
    /// Reports, in one call, whether the process still has work the idle timer must not cut off.
    func idleProbe() async -> NativeAgentRuntimeIdleProbe
}

/// How a runtime takes a message while it's answering another one.
enum NativeAgentRuntimeSteeringSupport: Equatable {
    /// The running process hasn't said yet.
    case undetermined
    /// A message sent with `.duringReply` joins the reply in progress.
    case duringReply
    /// A message sent during a reply has to interrupt it.
    case interruptOnly
    /// No usable process: it's missing, stopping, or failed. Nothing can be sent to it.
    case unavailable
}

/// How a message is written to a native runtime.
enum NativeAgentRuntimeMessageDelivery: Equatable {
    case standard
    /// The runtime takes the message into the reply it's running. It needs
    /// `steeringSupport == .duringReply`.
    case duringReply
}

/// One generation of a native runtime's event stream.
struct NativeAgentRuntimeEventStreamHandle {
    let generation: UInt64
    let stream: AsyncStream<NativeAgentRuntimeEvent>
}

extension NativeAgentRuntimeControlling {
    /// For runtimes that never replace their stream. A runtime that does must override this.
    var eventStreamSnapshot: (generation: UInt64, stream: AsyncStream<NativeAgentRuntimeEvent>) {
        get async {
            let stream = await events
            return (0, stream)
        }
    }

    var eventStreamHandle: NativeAgentRuntimeEventStreamHandle {
        get async {
            let snapshot = await eventStreamSnapshot
            return NativeAgentRuntimeEventStreamHandle(generation: snapshot.generation, stream: snapshot.stream)
        }
    }

    func sendUserMessage(_ text: String) async throws -> UUID {
        try await sendUserMessage(text, delivery: .standard)
    }

    func cleanupConversation(_ handle: ProviderConversationCleanupHandle, action: ProviderConversationCleanupAction) async -> ProviderConversationCleanupOutcome {
        .unsupported(message: "Native runtime has no local API for \(action.rawValue) cleanup of conversations.")
    }

    /// For a runtime that keeps no record of what it was sent, which has nothing to compare with.
    @discardableResult
    func reconcileModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> Bool {
        false
    }
}

// MARK: - Current Claude-compatible native runtime aliases

// Native process control is still core-owned in this wave. These compatibility
// aliases let coordinators/runners depend on the provider-neutral contract
// while preserving the current Claude runtime DTO shapes. When a second native
// provider lands, the aliases become proper neutral DTOs and the Claude
// controller conforms via its own mapping.
// See docs/architecture/provider-plugins.md for the full bridge/adapter layout.
typealias NativeAgentRuntimeEvent = ClaudeNativeProcessSessionController.Event
typealias NativeAgentRuntimeSessionRef = ClaudeNativeProcessSessionController.SessionRef
typealias NativeAgentRuntimeTurnStatus = ClaudeNativeProcessSessionController.TurnStatus
typealias NativeAgentRuntimeRuntimeInitStatus = ClaudeNativeProcessSessionController.RuntimeInitStatus
typealias NativeAgentRuntimeInterruptOutcome = ClaudeNativeProcessSessionController.InterruptOutcome
typealias NativeAgentRuntimeControllerError = ClaudeNativeProcessSessionController.ControllerError
typealias NativeAgentRuntimeIdleProbe = ClaudeNativeProcessSessionController.IdleProbe
typealias NativeAgentRuntimeEffortLevel = ClaudeCodeEffortLevel

extension ClaudeNativeProcessSessionController: NativeAgentRuntimeControlling {}
