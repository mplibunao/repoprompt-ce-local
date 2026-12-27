import Foundation
@testable import RepoPromptApp

actor OracleControlledStream {
    /// The ID of the stream made last.
    private(set) var streamID: ChatStreamID?
    private var continuation: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation?
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []

    func makeStream() -> (
        id: ChatStreamID,
        stream: AsyncThrowingStream<ChatStreamOutput, Error>
    ) {
        var installedContinuation: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation?
        let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
            installedContinuation = continuation
        }
        continuation = installedContinuation
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        let id = ChatStreamID()
        streamID = id
        return (id, stream)
    }

    func waitUntilReady() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { continuation in
            readyWaiters.append(continuation)
        }
    }

    func yield(_ output: ChatStreamOutput) {
        continuation?.yield(output)
    }

    func finish() {
        continuation?.finish()
        continuation = nil
    }
}

/// A whole reply that DeepSeek Flash gave through OpenCode, with a shorter command.
let oracleToolRequestReply = """
<｜｜DSML｜｜ calls>
<｜｜DSML｜｜ invoke name="bash">
<｜｜DSML｜｜ parameter name="command" string="true">git status --short</｜｜DSML｜｜ parameter>
</｜｜DSML｜｜ invoke>
</｜｜DSML｜｜ calls>
"""
