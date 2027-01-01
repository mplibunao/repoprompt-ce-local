import Foundation

/// Runs the model checks or the Oracle questions of one provider. Each task starts the provider's CLI, so whoever
/// stops the provider has to end the running ones.
actor ACPTaskRunner {
    private var tasks: [UUID: (cancel: @Sendable () -> Void, end: @Sendable () async -> Void)] = [:]
    private var isShutdown = false

    func run<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard !isShutdown else { throw CancellationError() }
        let id = UUID()
        let task = Task { try await work() }
        tasks[id] = ({ task.cancel() }, { _ = await task.result })
        defer { tasks[id] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Cancels the running tasks and waits until they have ended. The app's quit waits for this, so at `limit` it goes
    /// on without a task that is stuck. Without a limit it waits for every task, even when its caller is cancelled.
    func shutdown(limit: Duration? = .seconds(2)) async {
        isShutdown = true
        let running = Array(tasks.values)
        guard !running.isEmpty else { return }
        running.forEach { $0.cancel() }
        guard let limit else {
            for task in running {
                await task.end()
            }
            return
        }
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        Task {
            for task in running {
                await task.end()
            }
            end.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            end.finish()
        }
        for await _ in ended {}
        timer.cancel()
    }
}

extension ACPAgentSessionController {
    /// Runs `work` and shuts the controller down when it ends, fails or is cancelled. A request to the CLI
    /// outlasts a cancelled task. This wait doesn't, so a cancelled check goes straight to the shutdown, which
    /// ends the request and the process.
    nonisolated func runThenShutDown<Value: Sendable>(
        _ work: @escaping @Sendable (ACPAgentSessionController) async throws -> Value
    ) async throws -> Value {
        let (results, result) = AsyncThrowingStream.makeStream(of: Value.self)
        Task {
            do {
                try await result.yield(work(self))
                result.finish()
            } catch {
                result.finish(throwing: error)
            }
        }
        do {
            guard let value = try await results.first(where: { _ in true }) else { throw CancellationError() }
            await shutdown()
            return value
        } catch {
            await shutdown()
            throw error
        }
    }
}
