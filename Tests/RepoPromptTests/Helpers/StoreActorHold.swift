import Foundation

/// Blocks the first thread that enters until `release()`; later callers return at once.
/// Installed as a synchronous store hook, it holds the store actor.
final class StoreActorHold: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false

    var hasEntered: Bool {
        condition.withLock { entered }
    }

    func enterAndBlockUntilReleased() {
        condition.lock()
        defer { condition.unlock() }
        guard !entered else { return }
        entered = true
        while !released {
            condition.wait()
        }
    }

    func release() {
        condition.withLock {
            released = true
            condition.broadcast()
        }
    }
}
