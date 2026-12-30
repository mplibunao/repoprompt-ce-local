import Foundation
import os

/// What this window last read from a chat's file or wrote to it. A save compares its copy with this record to tell
/// this window's changes from another window's. All copies of a chat share one record, and it's never written to disk.
final class ChatFileRecord: Equatable, Sendable {
    private struct State {
        /// A hash of each message, or `nil` while the chat is only listed.
        var messages: [UUID: Int]?
        var removedIDs: Set<UUID> = []
        /// Runs that a chat with unsaved changes took over from its file.
        var readRunIDs: Set<UUID?> = []
        var details: (name: String, tabID: UUID?, agentSessionID: UUID?, agentRunID: UUID?, laneOutcome: OracleLaneOutcome?)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Each read makes a new record, so a row that was read again while its messages load counts as changed even if it looks the same.
    static func == (lhs: ChatFileRecord, rhs: ChatFileRecord) -> Bool {
        lhs === rhs
    }

    func markRemoved(_ ids: Set<UUID>) {
        state.withLock { $0.removedIDs.formUnion(ids) }
    }

    /// A run read from the file is not a local change, so a save leaves the run that the file has by then.
    func markRead(runID: UUID?) {
        state.withLock { _ = $0.readRunIDs.insert(runID) }
    }

    /// Whether these are the messages that this window last read or saved.
    func holds(_ messages: [StoredMessage]) -> Bool {
        let hashes = Dictionary(messages.map { ($0.id, Self.contentHash($0)) }) { $1 }
        return state.withLock { $0.messages == hashes }
    }

    /// Records this window's version, even where the file keeps another window's. With the other name or text in the
    /// record, this window's older one would look like a change, and the next save would undo the other window's.
    func update(from chat: ChatSession, includingMessages: Bool) {
        let hashes = includingMessages ? chat.messages.map { ($0.id, Self.contentHash($0)) } : []
        state.withLock {
            // A group's status belongs to its messages, so a save of only the details leaves it for the next full save.
            let laneOutcome = includingMessages || $0.details == nil ? chat.oracleLaneOutcome : $0.details?.laneOutcome
            $0.details = (chat.name, chat.composeTabID, chat.agentModeSessionID, chat.agentModeRunID, laneOutcome)
            guard includingMessages else { return }
            $0.messages = ($0.messages ?? [:]).merging(hashes) { $1 }
        }
    }

    /// Returns `file` with everything that this window changed in `chat`. Without a file, all of `chat` is new.
    func merge(_ chat: ChatSession, into file: ChatSession?, onlyDetails: Bool) throws -> ChatSession {
        let known = state.withLock { $0 }
        // A chat that was only listed can't replace a lost file, because it lacks the messages.
        guard file != nil || chat.messageCount == nil || (known.messages != nil && !chat.messages.isEmpty) else { throw CocoaError(.fileNoSuchFile) }
        let saved = file ?? chat
        var merged = onlyDetails ? saved : chat
        merged.savedAt = saved.savedAt
        merged.fileRecord = saved.fileRecord
        merged.name = chat.name == known.details?.name ? saved.name : chat.name
        merged.composeTabID = chat.composeTabID == known.details?.tabID ? saved.composeTabID : chat.composeTabID
        merged.agentModeSessionID = chat.agentModeSessionID == known.details?.agentSessionID ? saved.agentModeSessionID : chat.agentModeSessionID
        let isReadRun = chat.agentModeRunID == known.details?.agentRunID || known.readRunIDs.contains(chat.agentModeRunID)
        merged.agentModeRunID = isReadRun ? saved.agentModeRunID : chat.agentModeRunID
        guard !onlyDetails else { return merged }
        merged.oracleLaneOutcome = chat.oracleLaneOutcome == known.details?.laneOutcome ? saved.oracleLaneOutcome : chat.oracleLaneOutcome

        // An unchanged message that is missing from the file was deleted in another window and isn't added again.
        var changed = chat.messages.filter {
            !known.removedIDs.contains($0.id) && (file == nil || known.messages?[$0.id] != Self.contentHash($0))
        }
        merged.messages = (file?.messages ?? []).filter { !known.removedIDs.contains($0.id) }.map { message in
            guard let index = changed.firstIndex(where: { $0.id == message.id }) else { return message }
            var newer = changed.remove(at: index)
            newer.sequenceIndex = message.sequenceIndex
            return Self.contentHash(newer) == Self.contentHash(message) ? message : newer
        }
        for var message in changed {
            message.sequenceIndex = max(message.sequenceIndex, (merged.messages.last?.sequenceIndex ?? -1) + 1)
            merged.messages.append(message)
        }
        return merged
    }

    /// Covers what can change in a saved message. A missing list of paths means the same as an empty one.
    private static func contentHash(_ message: StoredMessage) -> Int {
        let content: [AnyHashable?] = [
            message.rawText, message.allowedFilePaths ?? [], message.promptTokens, message.completionTokens, message.cost, message.modelName
        ]
        return content.hashValue
    }
}
