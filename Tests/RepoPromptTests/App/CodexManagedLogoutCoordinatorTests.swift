import Foundation
@testable import RepoPromptApp
import XCTest

@MainActor
final class CodexManagedLogoutCoordinatorTests: XCTestCase {
    func testLogoutFailureUnfencesNewWorkWithoutClaimingSuccess() async {
        let fence = CodexManagedSessionFence()
        let participant = ManagedLogoutParticipant()
        let coordinator = CodexManagedLogoutCoordinator(
            fence: fence,
            logoutOperation: { .failed(message: "logout rejected") }
        )

        let result = await coordinator.stopSessionsAndSignOut(participants: [participant])

        XCTAssertEqual(result, .failed(message: "logout rejected"))
        XCTAssertEqual(participant.stopCount, 1)
        XCTAssertFalse(fence.isFenced)
        XCTAssertFalse(fence.isLogoutInProgress)
    }

    func testLogoutFailureRunsRestartableTeardownRecoveryOnce() async {
        let fence = CodexManagedSessionFence()
        let participant = ManagedLogoutParticipant()
        let teardownCounter = ManagedLogoutCounter()
        let recoveryCounter = ManagedLogoutCounter()
        let coordinator = CodexManagedLogoutCoordinator(
            fence: fence,
            logoutOperation: { .failed(message: "logout rejected") }
        )

        let result = await coordinator.stopSessionsAndSignOut(
            participants: [participant],
            additionalTeardown: { teardownCounter.increment() },
            failedLogoutRecovery: { recoveryCounter.increment() }
        )

        XCTAssertEqual(result, .failed(message: "logout rejected"))
        XCTAssertEqual(teardownCounter.value, 1)
        XCTAssertEqual(recoveryCounter.value, 1)
        XCTAssertFalse(fence.isFenced)
        XCTAssertFalse(fence.isLogoutInProgress)
    }

    /// While Codex signs out, a Codex chat can't send, and its composer says why. If the sign-out
    /// fails, the reason goes away and the chat can send again.
    func testCodexChatSaysWhyItCannotSendDuringASignOut() async {
        let viewModel = AgentModeViewModel(codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("No run starts here.") })
        viewModel.test_agentAvailabilityContextOverride = .init(claudeCodeAvailable: true, codexAvailable: true, openCodeAvailable: false)
        viewModel.selectedAgent = .codexExec
        let composer = viewModel.ui.composer
        XCTAssertTrue(composer.props.canSendWithCurrentProvider, "Precondition: Codex is connected.")
        XCTAssertNil(composer.props.unavailableSelectedAgentMessage)

        func waitForComposer(canSend: Bool) async {
            let updated = expectation(description: "The composer can send: \(canSend)")
            let update = composer.$props.first { $0.canSendWithCurrentProvider == canSend }.sink { _ in updated.fulfill() }
            await fulfillment(of: [updated], timeout: 5)
            update.cancel()
        }

        let fence = CodexManagedSessionFence.shared
        let signOut = fence.beginLogout()
        defer { fence.finishLogout(token: signOut, succeeded: false) }
        await waitForComposer(canSend: false)
        XCTAssertEqual(composer.props.unavailableSelectedAgentMessage, CodexManagedSessionFence.blockedMessage)

        fence.finishLogout(token: signOut, succeeded: false)
        await waitForComposer(canSend: true)
        XCTAssertNil(composer.props.unavailableSelectedAgentMessage)
    }

    func testConfirmationDecisionSeamOffersOnlyCancelOrDestructiveStopAndSignOut() {
        XCTAssertFalse(CodexManagedSignOutConfirmation.shouldProceed(with: .cancel))
        XCTAssertTrue(CodexManagedSignOutConfirmation.shouldProceed(with: .stopSessionsAndSignOut))
        XCTAssertEqual(CodexManagedSignOutConfirmation.cancelTitle, "Cancel")
        XCTAssertEqual(CodexManagedSignOutConfirmation.confirmTitle, "Stop Sessions & Sign Out")
    }
}

@MainActor
private final class ManagedLogoutCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

@MainActor
private final class ManagedLogoutParticipant: CodexManagedSessionShutdownParticipant {
    private(set) var stopCount = 0

    func stopCodexSessionsForManagedLogout() async {
        stopCount += 1
    }
}
