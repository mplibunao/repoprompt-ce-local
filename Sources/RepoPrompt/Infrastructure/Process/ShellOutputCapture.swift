import Darwin
import Foundation
import os

/// Reads one output pipe of a shell the app runs to look something up, and hands back everything
/// the shell wrote once it has exited.
///
/// The output is complete when the reader reaches EOF, or when the pipe is empty after the shell
/// has exited. The exit means that every write the shell made has completed, and an empty pipe then
/// holds none of its bytes. EOF isn't required because a background process started by the shell's
/// startup files can inherit the pipe and keep it open long after the shell exits.
/// `CLIProcessRunner` keeps an empty pipe open for longer, because a tool's descendants can still
/// be writing results after the tool exits. A shell lookup needs only what the shell itself wrote.
///
/// Only the reader writes `data` and `readFailure`. The caller reads them only after a join that
/// succeeded, which orders the reader's writes before the caller's reads.
final class ShellOutputCapture: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.repoprompt.process", category: "ShellOutputCapture")
    /// A finished reader ends a join at once, so this only sets how often the drain rechecks the pipe.
    private static let joinInterval = DispatchTimeInterval.milliseconds(10)
    /// The last join after the deadline waits only for a reader that has already taken every byte
    /// to be scheduled and store them, which a busy machine can delay.
    private static let finalJoinLimit = DispatchTimeInterval.seconds(1)

    private let endpoint: PipeEndpoint
    private let finished = DispatchGroup()
    private var data = Data()
    private var readFailure: Int32?

    /// Takes over `handle` and starts reading. `beforeRead` lets a test hold the reader back. When
    /// this throws, `handle` is left open for the caller.
    init(adopting handle: FileHandle, beforeRead: (@Sendable () -> Void)? = nil) throws {
        do {
            endpoint = try PipeEndpoint(adopting: handle, role: .output)
        } catch {
            let failure = (error as? PipeEndpointError)?.errnoValue ?? 0
            Self.logger.error("Adopting a shell output pipe failed: errno \(failure, privacy: .public)")
            throw error
        }
        finished.enter()
        // The closure keeps the capture alive until the reader has finished.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            beforeRead?()
            let failure = endpoint.readOutput { data.append($0) }
            readFailure = failure
            endpoint.close()
            if let failure {
                Self.logger.error("Reading shell output failed: errno \(failure, privacy: .public)")
            }
            finished.leave()
        }
    }

    /// Call after the shell has exited. Returns everything it wrote, or nil when a read failed or
    /// when, once `deadline` has passed, the pipe isn't known to be empty or the reader doesn't
    /// finish within `finalJoinLimit`. The pipe is checked when the drain runs, so a drain called
    /// after `deadline` still succeeds if its reader has emptied the pipe by then. `afterFirstCheck`
    /// lets a test act once the drain has checked the pipe for the first time.
    func drainedData(deadline: DispatchTime, afterFirstCheck: (() -> Void)? = nil) -> Data? {
        var afterFirstCheck = afterFirstCheck
        while true {
            // Every byte the shell wrote is either in the pipe or already taken by a finished
            // read(2), and an empty pipe holds none of its output. Retiring it ends a read that would
            // otherwise wait for EOF from a process holding an inherited copy of the write end. A
            // count that can't be read (nil while open) doesn't count as empty.
            if endpoint.bufferedByteCount() == 0 {
                endpoint.retire()
            }
            afterFirstCheck?()
            afterFirstCheck = nil
            if finished.wait(timeout: .now() + Self.joinInterval) == .success {
                return readFailure == nil ? data : nil
            }
            if DispatchTime.now() >= deadline {
                // The count is read before the state. An endpoint never returns to open, and reading
                // in this order keeps a nil count from one that's no longer open from being mistaken
                // for a count that couldn't be read.
                let unread = endpoint.bufferedByteCount()
                let stillOpen = endpoint.isOpen
                endpoint.retire()
                // An empty pipe, or an endpoint already retired or closed, means the reader has
                // taken every byte and only has to store them, so it gets one last join.
                if unread == 0 || !stillOpen, finished.wait(timeout: .now() + Self.finalJoinLimit) == .success {
                    return readFailure == nil ? data : nil
                }
                let unreadDescription = unread.map(String.init) ?? (stillOpen ? "unknown" : "retired")
                // What the reader has so far can end in a cut-off line that still parses, such as
                // a truncated path. An unfinished read therefore returns nil.
                Self.logger.error(
                    "Shell output was not drained by the deadline; unread bytes: \(unreadDescription, privacy: .public)"
                )
                return nil
            }
        }
    }

    /// Ends the reader without waiting for it. Does nothing after a finished drain.
    func stop() {
        endpoint.retire()
    }
}
