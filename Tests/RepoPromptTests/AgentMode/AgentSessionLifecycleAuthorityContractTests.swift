import Foundation
@testable import RepoPromptApp
import XCTest

@MainActor
final class AgentSessionLifecycleAuthorityContractTests: XCTestCase {
    func testAlreadySavedWorkspaceIsAdmittedWhenBindingIsCurrent() {
        let authority = AgentSessionLifecycleAuthority()
        let workspaceID = UUID()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .notRequired(workspaceID: workspaceID),
                targetWorkspaceID: workspaceID,
                bindingStillCurrent: true
            ),
            .commit
        )
    }

    func testPersistedTargetWorkspaceIsAdmittedWhenBindingIsCurrent() {
        let authority = AgentSessionLifecycleAuthority()
        let workspaceID = UUID()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .persisted(
                    workspaceID: workspaceID,
                    stateVersion: 7
                ),
                targetWorkspaceID: workspaceID,
                bindingStillCurrent: true
            ),
            .commit
        )
    }

    func testRejectedPersistenceRollsBack() {
        let authority = AgentSessionLifecycleAuthority()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .rejected(reason: "save rejected"),
                targetWorkspaceID: UUID(),
                bindingStillCurrent: true
            ),
            .rollback(.workspacePersistenceRejected)
        )
    }

    func testStaleBindingRollsBackAfterAcceptedPersistence() {
        let authority = AgentSessionLifecycleAuthority()
        let workspaceID = UUID()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .notRequired(workspaceID: workspaceID),
                targetWorkspaceID: workspaceID,
                bindingStillCurrent: false
            ),
            .rollback(.sessionIdentityChanged)
        )
    }

    func testPersistedDifferentWorkspaceRollsBack() {
        let authority = AgentSessionLifecycleAuthority()
        let workspaceID = UUID()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .persisted(
                    workspaceID: UUID(),
                    stateVersion: 7
                ),
                targetWorkspaceID: workspaceID,
                bindingStillCurrent: true
            ),
            .rollback(.workspaceChanged)
        )
    }

    /// A merge has already kept what this window changed. The tab with the loaded chat then keeps only its
    /// link to that chat, and a pin keeps nothing.
    func testAMergedTabKeepsOnlyTheLinkToItsLoadedChat() throws {
        let session = UUID()
        let otherSession = UUID()
        let live = ComposeTabState(name: "Live", activeAgentSessionID: session)
        let linked = ComposeTabState(name: "Linked", activeAgentSessionID: UUID())
        let closed = ComposeTabState(name: "Closed", activeAgentSessionID: UUID())
        let stashed = ComposeTabState(name: "Stashed", activeAgentSessionID: UUID())
        let pinned = ComposeTabState(name: "Pinned", isPinned: true)
        let closedPin = ComposeTabState(name: "Closed pin", isPinned: true)
        let pinnedTabs: Set = [pinned.id, closedPin.id]
        let current = WorkspaceModel(
            name: "Workspace",
            repoPaths: [],
            composeTabs: [live, linked, closed, stashed, pinned, closedPin]
        )

        var merged = current
        merged.composeTabs = [live, linked, pinned]
        merged.composeTabs[0].name = "Live there"
        merged.composeTabs[0].activeAgentSessionID = nil
        merged.composeTabs[1].name = "Linked there"
        merged.composeTabs[2].name = "Pinned there"
        merged.composeTabs[2].isPinned = false
        merged.composeTabs[2].activeAgentSessionID = otherSession
        merged.stashedTabs = [StashedTab(tab: stashed)]
        merged.stashedTabs[0].tab.name = "Stashed there"

        let claims = current.composeTabs.map { tab in
            AgentSessionLifecycleAuthority.ProtectionClaim(
                identity: .init(
                    workspaceID: current.id,
                    tabID: tab.id,
                    sessionID: tab.activeAgentSessionID,
                    persistentBindingGeneration: nil,
                    bindingTransitionGeneration: 0
                ),
                tab: tab,
                isLive: !pinnedTabs.contains(tab.id),
                isActive: false,
                isPinned: tab.isPinned,
                hasActiveRun: false
            )
        }
        let outcome = AgentSessionLifecycleAuthority().reconcileProjection(
            projectedWorkspaces: [merged],
            currentWorkspaces: [current],
            mergedWorkspaceIDs: [current.id],
            claims: claims
        )
        let tabs = try XCTUnwrap(outcome.workspaces.first).composeTabs
        XCTAssertEqual(tabs.map(\.name), ["Live there", "Linked there", "Closed", "Stashed there", "Pinned there"])
        XCTAssertEqual(tabs.map(\.activeAgentSessionID), [
            session, linked.activeAgentSessionID, closed.activeAgentSessionID, stashed.activeAgentSessionID, otherSession
        ])
        XCTAssertFalse(tabs.contains(where: \.isPinned))
        XCTAssertEqual(outcome.workspaces.first?.stashedTabs, [])
        XCTAssertEqual(outcome.protectedClaimCount, 3, "the linked tab needed no protection")
    }
}
