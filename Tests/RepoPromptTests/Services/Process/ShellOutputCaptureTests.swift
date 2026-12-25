import Darwin
import Foundation
@testable import RepoPromptApp
import XCTest

final class ShellOutputCaptureTests: XCTestCase {
    func testShellQueryReturnsOutputReadAfterShellExit() {
        let stdoutReaderMayStart = DispatchSemaphore(value: 0)
        // Releases the reader even if the query returns before its first check.
        defer { stdoutReaderMayStart.signal() }

        let result = returningInTime(orElse: { stdoutReaderMayStart.signal() }) {
            CommandPathResolver.runShellQuery(
                shellPath: "/bin/sh",
                arguments: ["-c", "printf 'lookup result\\n'; printf 'diagnostic\\n' >&2"],
                environment: [:],
                beforeStdoutRead: { stdoutReaderMayStart.wait() },
                afterFirstStdoutCheck: { stdoutReaderMayStart.signal() }
            )
        }

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, Data("lookup result\n".utf8))
        XCTAssertEqual(result.stderr, Data("diagnostic\n".utf8))
    }

    func testEnvironmentCaptureParsesOutputReadAfterShellExit() {
        let stdoutReaderMayStart = DispatchSemaphore(value: 0)
        // Releases the reader even if the capture returns before its first check.
        defer { stdoutReaderMayStart.signal() }

        let captured = returningInTime(orElse: { stdoutReaderMayStart.signal() }) {
            CLIEnvironmentCache.test_captureEnvironment(
                arguments: ["-c", "printf 'FIRST=one\\nVALUE=two=three\\nLAST=complete'; printf 'diagnostic\\n' >&2"],
                beforeStdoutRead: { stdoutReaderMayStart.wait() },
                afterFirstStdoutCheck: { stdoutReaderMayStart.signal() }
            )
        }

        XCTAssertEqual(captured, ["FIRST": "one", "VALUE": "two=three", "LAST": "complete"])
    }

    func testDrainReturnsOutputWhileAnotherWriterKeepsPipeOpen() throws {
        // In the second case the deadline passes while the reader, having emptied the pipe, waits
        // for EOF.
        let cases: [(label: String, secondsUntilDeadline: TimeInterval)] = [
            ("deadline 5 seconds ahead", 5),
            ("deadline already passed", 0)
        ]
        for (label, secondsUntilDeadline) in cases {
            let deadline = DispatchTime.now() + secondsUntilDeadline
            let pipe = Pipe()
            // A second read end that only measures the pipe. Adoption closes the handle it takes,
            // so this one starts from a duplicate.
            let observer = try PipeEndpoint(
                adopting: FileHandle(
                    fileDescriptor: fcntl(pipe.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 0),
                    closeOnDealloc: true
                ),
                role: .output
            )
            defer { observer.close() }
            let readerMayStart = DispatchSemaphore(value: 0)
            defer { readerMayStart.signal() }
            let capture = try ShellOutputCapture(adopting: pipe.fileHandleForReading, beforeRead: { readerMayStart.wait() })
            // The write end stays open through the drain, as it does when a background process
            // inherited it.
            defer { try? pipe.fileHandleForWriting.close() }
            let payload = Data("complete output\n".utf8)
            try pipe.fileHandleForWriting.write(contentsOf: payload)

            // The first check finds the payload still in the pipe. The reader then empties it and
            // waits for EOF before the drain checks again.
            let drained = returningInTime(orElse: {
                readerMayStart.signal()
                try? pipe.fileHandleForWriting.close()
            }) {
                capture.drainedData(deadline: deadline, afterFirstCheck: {
                    readerMayStart.signal()
                    XCTAssertTrue(Self.waitUntilEmpty(observer), "\(label): the reader never emptied the pipe")
                })
            }

            XCTAssertEqual(drained, payload, label)
            if secondsUntilDeadline > 0 {
                XCTAssertLessThan(DispatchTime.now(), deadline, "\(label): the drain waited for its deadline")
            }
        }
    }

    func testDrainPastDeadlineWithUnreadOutputReturnsNothing() throws {
        let pipe = Pipe()
        let readerMayStart = DispatchSemaphore(value: 0)
        defer { readerMayStart.signal() }
        let capture = try ShellOutputCapture(adopting: pipe.fileHandleForReading, beforeRead: { readerMayStart.wait() })
        defer { try? pipe.fileHandleForWriting.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data("unread output\n".utf8))

        let drained = returningInTime(orElse: {
            readerMayStart.signal()
            try? pipe.fileHandleForWriting.close()
        }) {
            capture.drainedData(deadline: .now())
        }
        XCTAssertNil(drained)
    }

    /// Runs `body`, which must return within 10 seconds. After that, `release` frees whatever the
    /// test holds back. A drain that waits without a limit then fails the test instead of hanging
    /// the run.
    private func returningInTime<Result>(orElse release: @escaping () -> Void, _ body: () -> Result) -> Result {
        let limit = DispatchTime.now() + 10
        let escape = DispatchWorkItem(block: release)
        DispatchQueue.global().asyncAfter(deadline: limit, execute: escape)
        defer { escape.cancel() }
        let result = body()
        XCTAssertLessThan(DispatchTime.now(), limit, "the drain waited without a limit")
        return result
    }

    /// Polls until the pipe is empty, for at most 5 seconds.
    private static func waitUntilEmpty(_ observer: PipeEndpoint) -> Bool {
        let limit = Date().addingTimeInterval(5)
        while observer.bufferedByteCount() != 0 {
            guard Date() < limit else { return false }
            usleep(1000)
        }
        return true
    }
}
