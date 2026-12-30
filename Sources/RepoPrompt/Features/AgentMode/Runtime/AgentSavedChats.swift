import Foundation

/// Why another window keeps a chat that this one wants to show.
enum AgentChatInOtherWindow {
    /// The other window has it on screen.
    case open
    case running
    /// Claude can start a turn by itself when its background work ends.
    case backgroundWork
    case notSaved

    var message: String {
        switch self {
        case .open: "This chat is open in another window."
        case .running: "This chat is running in another window."
        case .backgroundWork: "Claude still has background work for this chat in another window. Stop it there, or wait."
        case .notSaved: "The other window couldn't save this chat. Use it there."
        }
    }

    var offersContinueHere: Bool {
        self == .open || self == .backgroundWork
    }
}

/// What all windows of the app share about saved chats, by session ID: the writes that are running, and
/// which session has the chat. The writes of one chat run in the order they were added.
///
/// Only one window has a chat loaded at a time. The others show where it is.
@MainActor
final class AgentSavedChats {
    static let shared = AgentSavedChats()

    private var last: [UUID: (id: UUID, finish: () async -> Void)] = [:]
    private var linked: [UUID: NSHashTable<AgentTabSession>] = [:]
    private let holders = NSMapTable<NSUUID, AgentTabSession>.strongToWeakObjects()

    func replaceLink(of session: AgentTabSession, from oldID: UUID?, to newID: UUID?) {
        if let oldID {
            linked[oldID]?.remove(session)
            release(oldID, by: session)
        }
        if let newID {
            let sessions = linked[newID] ?? .weakObjects()
            sessions.add(session)
            linked[newID] = sessions
        }
    }

    /// The session that has the chat loaded or is loading it. Only this one may save, run or change it.
    /// One whose window is gone doesn't count.
    func holder(of sessionID: UUID?) -> AgentTabSession? {
        guard let sessionID, let holder = holders.object(forKey: sessionID as NSUUID),
              holder.window != nil, holder.activeAgentSessionID == sessionID
        else { return nil }
        return holder
    }

    func setHolder(_ session: AgentTabSession) {
        guard let sessionID = session.activeAgentSessionID else { return }
        holders.setObject(session, forKey: sessionID as NSUUID)
        session.chatInOtherWindow = nil
    }

    /// The session no longer has the chat. Another window that waits for it may load it, unless one is
    /// already taking it.
    func release(_ sessionID: UUID?, by session: AgentTabSession, isTaken: Bool = false) {
        guard let sessionID, holders.object(forKey: sessionID as NSUUID) === session else { return }
        holders.removeObject(forKey: sessionID as NSUUID)
        if !isTaken {
            tellWaitingWindows(about: sessionID, chatIsFree: true)
        }
    }

    /// Tells the windows that show where the chat is. While it isn't free, they only update that.
    func tellWaitingWindows(about sessionID: UUID?, chatIsFree: Bool) {
        guard let sessionID, let sessions = linked[sessionID]?.allObjects else { return }
        for session in sessions where session.chatInOtherWindow != nil {
            session.window?.otherWindowChangedChat(of: session, isFree: chatIsFree)
        }
    }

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
