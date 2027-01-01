@testable import RepoPromptApp
import XCTest

@MainActor
final class TabActivityStoreTests: XCTestCase {
    private let key = WorkspaceSelectionIdentity(workspaceID: UUID(), tabID: UUID())
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// What a row and the switcher show for each combination of the agent's state and the tab's activity.
    func testRowStateFollowsTheAgentAndTheTabsActivity() {
        let claim = TabActivity.Builder(claimID: UUID(), startedAt: start, answerStartedAt: nil, canStop: true)
        let handedOver = TabActivity.Builder(
            claimID: claim.claimID, startedAt: start, answerStartedAt: start.addingTimeInterval(90), canStop: true
        )
        let later = start.addingTimeInterval(30)
        let unseen = TabActivity.Failure(id: UUID(), message: "Failed", at: start, chatID: nil, isUnseen: true)
        var seen = unseen
        seen.isUnseen = false

        let cases: [(String, AgentSessionRunState, AgentSessionRunState?, TabActivity?, TabActivityRowState)] = [
            ("nothing", .idle, nil, nil, .init(runState: .idle, attention: nil, signal: nil)),
            ("agent runs", .running, nil, nil, .init(runState: .running, attention: nil, signal: nil)),
            (
                "agent waits",
                .waitingForUser,
                .waitingForUser,
                nil,
                .init(runState: .waitingForUser, attention: .waitingForUser, signal: nil)
            ),
            (
                "Context Builder prepares",
                .idle,
                nil,
                TabActivity(builder: claim),
                .init(runState: .running, attention: nil, signal: .builder(since: start))
            ),
            (
                "Context Builder's answer",
                .idle,
                nil,
                TabActivity(builder: handedOver),
                .init(runState: .running, attention: nil, signal: .oracle(since: start.addingTimeInterval(90)))
            ),
            (
                "two questions",
                .idle,
                nil,
                TabActivity(questions: [UUID(): later, UUID(): start]),
                .init(runState: .running, attention: nil, signal: .oracle(since: start))
            ),
            (
                "discovery and a question",
                .idle,
                nil,
                TabActivity(builder: claim, questions: [UUID(): later]),
                .init(runState: .running, attention: nil, signal: .builder(since: start))
            ),
            (
                "agent waits while Context Builder runs",
                .waitingForUser,
                .waitingForUser,
                TabActivity(builder: claim),
                .init(runState: .running, attention: .waitingForUser, signal: .builder(since: start))
            ),
            (
                "unseen failure",
                .idle,
                nil,
                TabActivity(oracleFailure: unseen),
                .init(runState: .idle, attention: .failed, signal: nil)
            ),
            (
                "seen failure",
                .idle,
                nil,
                TabActivity(builderFailure: seen),
                .init(runState: .idle, attention: nil, signal: nil)
            ),
            ("old failed state, seen or restored", .failed, nil, nil, .init(runState: .failed, attention: nil, signal: nil)),
            (
                "a waiting agent outranks a failure",
                .waitingForApproval,
                nil,
                TabActivity(builderFailure: unseen),
                .init(runState: .waitingForApproval, attention: nil, signal: nil)
            ),
            (
                "a failure outranks the agent's other attention",
                .completed,
                .completed,
                TabActivity(builderFailure: unseen),
                .init(runState: .completed, attention: .failed, signal: nil)
            )
        ]
        for (label, runState, attention, activity, expected) in cases {
            XCTAssertEqual(
                TabActivityRowState.combine(agentRunState: runState, agentAttention: attention, activity: activity),
                expected,
                label
            )
        }
    }

    /// A failure is an event of its own: only a new run of its own kind clears it, and the answer a run finished stays
    /// when its claim ends. The Oracle's run of a claim begins at the handover, which clears an Oracle failure once.
    func testFailuresAndTheFinishedAnswerOutliveTheRunsAroundThem() {
        let store = TabActivityStore()
        let first = UUID()
        store.setBuilder(
            .init(claimID: first, startedAt: start, answerStartedAt: nil, canStop: true),
            workspaceID: key.workspaceID,
            tabID: key.tabID
        )
        store.recordFailure(.builder, for: key, id: first, message: "Discovery failed", chatID: nil, isUnseen: true)
        store.recordFailure(.oracle, for: key, id: UUID(), message: "No answer", chatID: "plan-1", isUnseen: true)
        let answer = ContextBuilderGeneratedAnswerRoute(workspaceID: key.workspaceID, tabID: key.tabID, chatID: "plan-2")
        store.recordBuilderAnswer(answer)
        store.setBuilder(nil, workspaceID: nil, tabID: key.tabID)
        XCTAssertEqual(store.activity(for: key)?.builderFailure?.message, "Discovery failed")
        XCTAssertEqual(store.activity(for: key)?.builderAnswer, answer, "The answer went with its claim")

        let question = UUID()
        store.setQuestions([key: [question: start]])
        XCTAssertNil(store.activity(for: key)?.oracleFailure, "A new question keeps an old Oracle failure")
        XCTAssertEqual(store.activity(for: key)?.builderFailure?.message, "Discovery failed", "A question cleared a Builder failure")
        store.setQuestions([:])

        store.recordFailure(.oracle, for: key, id: question, message: "No answer", chatID: nil, isUnseen: true)
        let second = UUID()
        store.setBuilder(
            .init(claimID: second, startedAt: start, answerStartedAt: nil, canStop: true),
            workspaceID: key.workspaceID,
            tabID: key.tabID
        )
        XCTAssertNil(store.activity(for: key)?.builderFailure, "A new claim keeps an old Builder failure")
        XCTAssertEqual(store.activity(for: key)?.oracleFailure?.message, "No answer", "A claim cleared an Oracle failure")
        XCTAssertEqual(store.tabsWithUnseenFailure(in: key.workspaceID), [key.tabID])

        let handedOver = TabActivity.Builder(claimID: second, startedAt: start, answerStartedAt: start.addingTimeInterval(90), canStop: true)
        store.setBuilder(handedOver, workspaceID: key.workspaceID, tabID: key.tabID)
        XCTAssertNil(store.activity(for: key)?.oracleFailure, "The handover keeps an old Oracle failure")
        store.recordFailure(.oracle, for: key, id: second, message: "Timed out", chatID: nil, isUnseen: true)
        store.setBuilder(handedOver, workspaceID: key.workspaceID, tabID: key.tabID)
        XCTAssertEqual(store.activity(for: key)?.oracleFailure?.message, "Timed out", "The same claim cleared a newer Oracle failure")
    }
}
