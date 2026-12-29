import Foundation

/// What all windows of the app share about saved chats, by session ID: the writes that are running. The
/// writes of one chat run in the order they were added.
@MainActor
final class AgentSavedChats {
    static let shared = AgentSavedChats()

    private var last: [UUID: (id: UUID, finish: () async -> Void)] = [:]

    /// Adds a write before this returns, so a read that begins afterward waits for it.
    func write<Success: Sendable>(
        sessionID: UUID,
        _ write: @escaping @MainActor () async throws -> Success
    ) -> Task<Success, Error> {
        let previous = last[sessionID]?.finish
        let id = UUID()
        let task = Task {
            defer {
                if last[sessionID]?.id == id {
                    last[sessionID] = nil
                }
            }
            await previous?()
            return try await write()
        }
        last[sessionID] = (id, { _ = await task.result })
        return task
    }

    /// Reading the chat's file before its last write has ended would bring back old content. Another write
    /// can be added while this waits.
    func waitForWrites(sessionID: UUID) async {
        while let write = last[sessionID] {
            await write.finish()
        }
    }

    func waitForAllWrites() async {
        for write in last.values {
            await write.finish()
        }
    }
}
