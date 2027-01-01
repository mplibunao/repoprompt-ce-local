import Foundation

/// Finds the answer in the run of an agent that works with tools: the message after its last tool call.
struct OracleAnswerCollector {
    /// The text between tool calls, in order. The last part becomes a progress note if another call follows.
    private var parts = [""]
    private var terminal: AIStreamResult?

    /// Takes the run's next result. Returns what it adds to the reasoning, if anything.
    mutating func take(_ result: AIStreamResult) throws -> AIStreamResult? {
        switch result.type {
        case "content":
            parts[parts.count - 1] += result.text ?? ""
            return nil
        case "tool_call":
            let note = Self.joined(parts.suffix(1) + ["[\(result.toolName ?? "tool")]"])
            parts.append("")
            return AIStreamResult(type: "reasoning", text: nil, reasoning: note + "\n\n")
        case "reasoning":
            return result
        case "message_stop", AIStreamResult.incompleteType:
            terminal = result.normalizedTerminalResult
            return nil
        case "error":
            throw AIProviderError.invalidResponse(detail: result.text ?? "The agent reported an error.")
        default:
            return nil
        }
    }

    var endedInRefusal: Bool {
        terminal?.stopReason == "refusal"
    }

    /// The answer, once the run has ended. Without one, all text of the run, reported as incomplete.
    func completion() -> AICompletionResult {
        let answer = Self.joined(parts.suffix(1))
        let outcome: AIProviderCompletionOutcome = if let terminal {
            if terminal.type == AIStreamResult.incompleteType {
                .incomplete(reason: terminal.stopReason ?? "unknown")
            } else if answer.isEmpty {
                .incomplete(reason: "the turn ended without an answer")
            } else {
                .completed
            }
        } else {
            .incomplete(reason: "stream_ended_without_terminal")
        }
        return AICompletionResult(
            text: answer.isEmpty ? Self.joined(parts) : answer,
            promptTokens: terminal?.promptTokens,
            completionTokens: terminal?.completionTokens,
            cost: terminal?.cost,
            completionOutcome: outcome
        )
    }

    /// Keeps spaces at the start, which can be the indent of a code block.
    private static func joined(_ parts: some Sequence<String>) -> String {
        parts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { $0.trimmingCharacters(in: .newlines) }
            .joined(separator: "\n\n")
    }
}
