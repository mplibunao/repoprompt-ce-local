import Foundation

/// Puts a question to a model through `agy acp`, which works in the project's folders as an agent with its own
/// tools. Each question starts its own process, which ends with the answer.
final class AntigravityOracleProvider: AIProvider {
    private let launchResolver: AntigravityLaunchResolver
    private let temporaryDirectory: URL
    private let questions = ACPTaskRunner()

    init(
        launchResolver: AntigravityLaunchResolver = AntigravityLaunchResolver(),
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        self.launchResolver = launchResolver
        self.temporaryDirectory = temporaryDirectory
    }

    /// The answer arrives whole at the end. Until then, data from `agy` renews the waiting budget, so a process that
    /// goes silent still times out.
    func streamMessage(
        _ aiMessage: AIMessage,
        model: AIModel,
        maxTokens _: Int? = nil
    ) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
        ProviderPendingCompletionStream.make { report in
            try await self.complete(aiMessage, model: model, report: report)
        }
    }

    func completeMessage(
        _ aiMessage: AIMessage,
        model: AIModel,
        maxTokens _: Int? = nil
    ) async throws -> AICompletionResult {
        try await complete(aiMessage, model: model, report: nil)
    }

    /// Ends every running question and waits until each has ended its process and removed its private folder.
    func dispose() async {
        await questions.shutdown(limit: nil)
    }

    /// Runs the question in a task of its own, so that a cancel ends this question only and `dispose()` can wait for
    /// a question that is still starting.
    private func complete(
        _ message: AIMessage,
        model: AIModel,
        report: ProviderPendingCompletionStream.Reporter?
    ) async throws -> AICompletionResult {
        try Task.checkCancellation()
        return try await questions.run { try await self.run(message, model: model, report: report) }
    }

    private func run(
        _ message: AIMessage,
        model: AIModel,
        report: ProviderPendingCompletionStream.Reporter?
    ) async throws -> AICompletionResult {
        try Task.checkCancellation()
        let prompt = try AntigravityOraclePrompt.make(for: message, temporaryDirectory: temporaryDirectory)
        let bridge = AntigravityACPBridge.make(
            model: model.modelName,
            workingFolder: prompt.workingFolder,
            additionalFolders: prompt.additionalFolders,
            launchResolver: launchResolver
        )

        var collector = OracleAnswerCollector()
        var failure: Error?
        do {
            // Cancelling this task ends the stream, which ends this question's process only.
            for try await result in try await bridge.streamAgentMessage(AgentMessage(userMessage: prompt.text)) {
                report?()
                if let note = try collector.take(result) {
                    report?.reasoning(note)
                }
            }
        } catch {
            failure = error
        }
        // A cancel doesn't reach a process that is still waiting for the answer to a declined request.
        await bridge.dispose()
        prompt.removePrivateFolder()

        if let failure {
            // After a refusal the stream can still fail, and the text so far is the answer that was paid for.
            guard !(failure is CancellationError), collector.endedInRefusal else {
                throw failure
            }
            return collector.completion()
        }
        try Task.checkCancellation()
        return collector.completion()
    }
}
