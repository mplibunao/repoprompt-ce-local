import Foundation

/// Why Context Builder can't run on the agent and model chosen for it. It then fails with this reason
/// and doesn't take others, because the choice also decides which provider reads the code.
/// `noAgentReady` and `launchCheckRunning` are for when nothing is chosen.
enum ContextBuilderSelectionProblem: LocalizedError, Equatable {
    case notConnected(AgentProviderKind)
    case checkFailed(AgentProviderKind)
    case checkTimedOut(AgentProviderKind)
    case unusableModel(String, AgentProviderKind, usable: [String])
    case noAgentReady
    case launchCheckRunning

    /// Shown in the app, below the choice and as the result of a run.
    var message: String {
        switch self {
        case let .notConnected(agent):
            return "\(agent.displayName) is chosen for Context Builder, but it isn't connected. Connect it in Settings > CLI Providers, or choose another agent in Settings > Agent Models."
        case let .checkFailed(agent):
            return "\(agent.displayName) is chosen for Context Builder, but its connection check failed. \(Self.retry(agent))"
        case let .checkTimedOut(agent):
            return "\(agent.displayName) is chosen for Context Builder, but it didn't answer its connection check in time. \(Self.retry(agent))"
        case let .unusableModel(modelRaw, agent, usable):
            let examples = usable.isEmpty ? "" : ", such as " + usable.map { "`\($0)`" }.joined(separator: ", ")
            return "Context Builder can't use the model `\(modelRaw)`, which is chosen for it with \(agent.displayName). Choose another model in Settings > Agent Models\(examples)."
        case .noAgentReady:
            return "No agent is ready for Context Builder. Connect one in Settings > CLI Providers, or choose one in Settings > Agent Models."
        case .launchCheckRunning:
            return "RepoPrompt still checks which agents are ready. Try again in a moment, or choose an agent for Context Builder in Settings > Agent Models."
        }
    }

    /// The error of a `context_builder` call. The agent that reads it may be the only one who sees it.
    var errorDescription: String? {
        "Context Builder didn't start. \(message) Tell the user."
    }

    private static func retry(_ agent: AgentProviderKind) -> String {
        "Try again in a moment. If that doesn't help, reconnect \(agent.displayName) in Settings > CLI Providers, or choose another agent in Settings > Agent Models."
    }
}
