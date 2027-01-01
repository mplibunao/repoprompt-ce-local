import AppKit
import Darwin
@testable import RepoPromptApp
import XCTest

@_silgen_name("sigaction")
private func posixSigaction(
    _ signal: Int32,
    _ action: UnsafePointer<sigaction>?,
    _ previousAction: UnsafeMutablePointer<sigaction>?
) -> Int32

final class AppTerminationSignalRoutingTests: XCTestCase {
    func testSpawnResetsInheritedIgnoredRoutedSignalDispositions() throws {
        for routedSignal in AppTerminationSignalRouter.routedSignals {
            var previousAction = sigaction()
            guard posixSigaction(routedSignal, nil, &previousAction) == 0 else {
                XCTFail("Could not capture signal \(routedSignal) disposition: errno \(errno)")
                return
            }

            var ignoredAction = sigaction()
            ignoredAction.__sigaction_u.__sa_handler = SIG_IGN
            sigemptyset(&ignoredAction.sa_mask)
            ignoredAction.sa_flags = 0
            guard posixSigaction(routedSignal, &ignoredAction, nil) == 0 else {
                XCTFail("Could not ignore signal \(routedSignal): errno \(errno)")
                return
            }

            // Restore the complete disposition before waiting so this process-wide test state
            // cannot leak beyond the child launch boundary under test.
            var needsDispositionRestore = true
            defer {
                if needsDispositionRestore {
                    var action = previousAction
                    _ = posixSigaction(routedSignal, &action, nil)
                }
            }

            let sentinel = "SIGNAL_\(routedSignal)_WAS_IGNORED"
            let spawned = try ProcessLauncher.spawn(
                command: "/bin/sh",
                arguments: ["-c", "kill -\(routedSignal) $$; printf \(sentinel)"],
                environment: ProcessInfo.processInfo.environment,
                workingDirectory: nil
            )
            spawned.stdin?.closeFile()

            var action = previousAction
            guard posixSigaction(routedSignal, &action, nil) == 0 else {
                XCTFail("Could not restore signal \(routedSignal) disposition: errno \(errno)")
                return
            }
            needsDispositionRestore = false

            var rawStatus: Int32 = 0
            var waitResult: pid_t
            repeat {
                waitResult = waitpid(spawned.pid, &rawStatus, 0)
            } while waitResult == -1 && errno == EINTR

            let stdout = String(decoding: spawned.stdout.readDataToEndOfFile(), as: UTF8.self)

            XCTAssertEqual(waitResult, spawned.pid, "signal \(routedSignal)")
            XCTAssertEqual(
                ProcessTermination.decodeWaitStatus(rawStatus),
                .uncaughtSignal(signal: routedSignal),
                "signal \(routedSignal)"
            )
            XCTAssertFalse(stdout.contains(sentinel), "signal \(routedSignal)")
        }
    }

    func testInstallSuppressesDefaultDispositionBeforeObservationAndRoutesDeliveryExactlyOnce() {
        let observer = RecordingTerminationSignalObserver()
        var scheduledRequests: [() -> Void] = []
        var terminationRequestCount = 0
        let router = AppTerminationSignalRouter(
            observer: observer,
            scheduleTerminationRequest: { scheduledRequests.append($0) }
        ) {
            terminationRequestCount += 1
        }

        router.install()
        router.install()

        XCTAssertEqual(observer.events, [
            .ignoredDefaultDisposition(SIGTERM),
            .observed(SIGTERM)
        ])
        XCTAssertEqual(terminationRequestCount, 0)

        observer.recordedHandler?()
        observer.recordedHandler?()

        XCTAssertEqual(scheduledRequests.count, 1)
        XCTAssertEqual(terminationRequestCount, 0)

        scheduledRequests[0]()

        XCTAssertEqual(terminationRequestCount, 1)
    }

    @MainActor
    func testDefaultSchedulerDefersTerminationUntilSignalCallbackReturns() async {
        let observer = RecordingTerminationSignalObserver()
        let terminationRequested = expectation(description: "termination requested")
        var signalCallbackReturned = false
        var requestObservedCallbackReturn = false
        let router = AppTerminationSignalRouter(observer: observer) {
            requestObservedCallbackReturn = signalCallbackReturned
            terminationRequested.fulfill()
        }
        router.install()

        observer.recordedHandler?()

        XCTAssertFalse(requestObservedCallbackReturn)
        signalCallbackReturned = true
        await fulfillment(of: [terminationRequested], timeout: 1)
        XCTAssertTrue(requestObservedCallbackReturn)
    }

    @MainActor
    func testAQuitWithNothingAtRiskAsksNothing() {
        let coordinator = AppQuitCoordinator()
        coordinator.findReadOnlyEdits = { ([:], nil) }
        coordinator.presentConfirmation = { _ in
            XCTFail("nothing is at risk")
            return .abort
        }
        var shutdowns = 0

        XCTAssertEqual(coordinator.admitTermination { shutdowns += 1 }, .terminateLater)
        XCTAssertEqual(shutdowns, 1)
    }

    @MainActor
    func testSignalTerminationDoesNotAskForReadOnlyConsent() {
        let coordinator = AppQuitCoordinator()
        coordinator.findReadOnlyEdits = { ([UUID(): "Draft"], nil) }
        var (questions, interruptions, shutdowns) = (0, 0, 0)
        let quit = { coordinator.admitTermination { shutdowns += 1 } }
        coordinator.interruptConfirmation = { interruptions += 1 }
        coordinator.presentConfirmation = { _ in
            questions += 1
            return .alertSecondButtonReturn
        }

        // AppKit can refuse a signal's quit before it asks the app. The next quit then asks as usual.
        coordinator.terminateOnSignal {}
        XCTAssertEqual(quit(), .terminateCancel)
        coordinator.terminateOnSignal { XCTAssertEqual(quit(), .terminateLater) }
        XCTAssertEqual(questions, 1)
        XCTAssertEqual(interruptions, 0)

        coordinator.terminateOnSignal { XCTFail("the shutdown has begun") }
        XCTAssertEqual(quit(), .terminateLater)
        XCTAssertEqual(shutdowns, 1)
    }

    @MainActor
    func testSignalTerminationEndsAnOpenReadOnlyConsentQuestion() {
        let coordinator = AppQuitCoordinator()
        coordinator.findReadOnlyEdits = { ([UUID(): "Draft"], nil) }
        var (questions, interruptions, shutdowns) = (0, 0, 0)
        let quit = { coordinator.admitTermination { shutdowns += 1 } }
        coordinator.interruptConfirmation = { interruptions += 1 }
        // The presenter and the coordinator hold each other.
        defer { coordinator.presentConfirmation = { _ in .abort } }
        coordinator.presentConfirmation = { _ in
            questions += 1
            coordinator.terminateOnSignal {
                XCTFail("terminate during the question ends the app at once, without the saves")
            }
            return .abort
        }

        XCTAssertEqual(quit(), .terminateLater)
        XCTAssertEqual(questions, 1)
        XCTAssertEqual(interruptions, 1)

        coordinator.terminateOnSignal { XCTFail("the shutdown has begun") }
        XCTAssertEqual(quit(), .terminateLater)
        XCTAssertEqual(shutdowns, 1)
    }
}

private final class RecordingTerminationSignalObserver: TerminationSignalObserving {
    enum Event: Equatable {
        case ignoredDefaultDisposition(Int32)
        case observed(Int32)
    }

    private(set) var events: [Event] = []
    private(set) var recordedHandler: (() -> Void)?

    func ignoreDefaultDisposition(for signal: Int32) {
        events.append(.ignoredDefaultDisposition(signal))
    }

    func observe(_ signal: Int32, handler: @escaping () -> Void) {
        events.append(.observed(signal))
        recordedHandler = handler
    }
}
