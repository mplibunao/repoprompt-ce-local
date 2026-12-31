import Foundation
@testable import RepoPromptApp
import XCTest

@MainActor
final class AgentComposerSubmissionAttemptTests: XCTestCase {
    func testComposerProductionEqualityRejectsLiveTabChangeBeforePropsCatchUp() {
        let sourceTabID = UUID()
        let destinationTabID = UUID()

        XCTAssertTrue(
            AgentComposerView.hasEquivalentRenderIdentity(
                lhsProps: .empty,
                lhsPlaceholderText: "Send a message...",
                lhsCurrentTabID: sourceTabID,
                rhsProps: .empty,
                rhsPlaceholderText: "Send a message...",
                rhsCurrentTabID: sourceTabID
            )
        )
        XCTAssertFalse(
            AgentComposerView.hasEquivalentRenderIdentity(
                lhsProps: .empty,
                lhsPlaceholderText: "Send a message...",
                lhsCurrentTabID: sourceTabID,
                rhsProps: .empty,
                rhsPlaceholderText: "Send a message...",
                rhsCurrentTabID: destinationTabID
            )
        )
    }

    func testNewSessionGoalControlPlaneSubmissionClearsSourceDraftAndPendingState() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
        let sourceSession = viewModel.session(for: sourceTabID)
        viewModel.test_setWorkspaceSwitchInFlight(false)
        let workflow = AgentWorkflow.build.definition
        let command = "/goal Keep composer cleanup deterministic"
        sourceSession.selectedAgent = .codexExec
        sourceSession.selectedWorkflow = workflow
        viewModel.storeDraftText(for: sourceTabID, command)

        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession))
        XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
        var destinationTabID: UUID?
        viewModel.test_submitUserTurnResultOverride = { text, tabID, rawDraftText in
            XCTAssertEqual(text, command)
            XCTAssertEqual(rawDraftText, command)
            XCTAssertNotEqual(tabID, sourceTabID)
            XCTAssertEqual(viewModel.session(for: tabID).selectedWorkflow, workflow)
            destinationTabID = tabID
            return .submittedControlPlaneCommand
        }
        defer { viewModel.test_submitUserTurnResultOverride = nil }

        let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
            text: command,
            target: target,
            createAndActivateSessionTab: { await viewModel.createAndActivateSessionTab() }
        )

        XCTAssertEqual(result, .submittedControlPlaneCommand)
        XCTAssertNotNil(destinationTabID)
        XCTAssertEqual(viewModel.retrieveDraftText(for: sourceTabID), "")
        XCTAssertNil(sourceSession.selectedWorkflow)
        XCTAssertNil(sourceSession.activeComposerSubmitAttempt)
    }

    /// A first send from a Compose tab starts its chat at Persistent. A refused send leaves the tab at
    /// Persistent for a retry, but not the chat it opened. After an accepted send the tab, which stays
    /// open for the next chat, takes the effort a run without one would use, and the visible controls
    /// stay with the new chat.
    func testFirstSendLeavesPersistentWithTheChatItStarts() async throws {
        let discovery = CodexDiscoveryTestState.capture()
        defer { discovery.restore() }
        CodexDiscoveryTestState.setDiscoveredModels([CodexDiscoveryTestState.remoteModel(
            "gpt-6.3-astra",
            efforts: ["low", "high", "persistent"],
            defaultEffort: "low",
            isDefault: true
        )])
        for accepted in [false, true] {
            let window = try await makeWindow()
            let viewModel = window.agentModeViewModel
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
            let sourceSession = viewModel.session(for: sourceTabID)
            viewModel.test_setWorkspaceSwitchInFlight(false)
            viewModel.test_codexCoordinator.recordLastUsedReasoningEffort(.high, forModelRaw: "gpt-6.3-astra")
            sourceSession.selectedAgent = .codexExec
            sourceSession.selectedModelRaw = "gpt-6.3-astra"
            sourceSession.selectedReasoningEffortRaw = "persistent"
            let draft = "Keep going for a day"
            viewModel.storeDraftText(for: sourceTabID, draft)
            let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession))
            XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
            var destinationEffort: String?
            var destinationTabID: UUID?
            viewModel.test_submitUserTurnResultOverride = { _, tabID, _ in
                destinationTabID = tabID
                destinationEffort = viewModel.session(for: tabID).selectedReasoningEffortRaw
                return accepted ? .submitted : .blocked(message: "refused")
            }

            let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
                text: draft,
                target: target,
                createAndActivateSessionTab: { await viewModel.createAndActivateSessionTab() }
            )
            viewModel.test_submitUserTurnResultOverride = nil

            XCTAssertEqual(result.isAcceptedSubmission, accepted)
            XCTAssertEqual(destinationEffort, "persistent", "accepted: \(accepted)")
            XCTAssertEqual(sourceSession.selectedReasoningEffortRaw, accepted ? "high" : "persistent")
            let destination = try viewModel.session(for: XCTUnwrap(destinationTabID))
            XCTAssertEqual(destination.selectedReasoningEffortRaw, accepted ? "persistent" : "high")
            if accepted {
                XCTAssertNotEqual(viewModel.currentTabID, sourceTabID)
                XCTAssertEqual(viewModel.selectedReasoningEffortRaw, "persistent", "the visible controls belong to the new chat")
            }
        }
    }

    /// A Compose tab stays open after its first send. Its next chat takes the last effort picked for the
    /// Claude model, not the previous chat's. An effort picked in the tab goes to its next chat, also
    /// after a refused send.
    func testAComposeTabStartsItsNextChatAtTheLastClaudeEffort() async throws {
        let keys = ["claudeCodeEffortLevel", "claudeCodeEffortLevelsByModelSlug"]
        let values = keys.map { UserDefaults.standard.object(forKey: $0) }
        addTeardownBlock { zip(keys, values).forEach { UserDefaults.standard.set($1, forKey: $0) } }
        let window = try await makeWindow()
        let viewModel = window.agentModeViewModel
        viewModel.test_agentAvailabilityContextOverride = .init()
        viewModel.test_setWorkspaceSwitchInFlight(false)
        let sonnet = "claude-sonnet-5-6"
        let sourceTabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let sourceSession = viewModel.session(for: sourceTabID)
        sourceSession.selectedAgent = .claudeCode
        sourceSession.selectedModelRaw = "\(sonnet):high"
        func modelOfTheNextChat(accepted: Bool = true) async throws -> String? {
            var model: String?
            viewModel.test_submitUserTurnResultOverride = { _, tabID, _ in
                model = viewModel.session(for: tabID).selectedModelRaw
                return accepted ? .submitted : .blocked(message: "refused")
            }
            defer { viewModel.test_submitUserTurnResultOverride = nil }
            let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession))
            XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
            let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
                text: "Look at this",
                target: target,
                createAndActivateSessionTab: { await viewModel.createAndActivateSessionTab() }
            )
            XCTAssertEqual(result.isAcceptedSubmission, accepted)
            return model
        }

        let first = try await modelOfTheNextChat()
        XCTAssertEqual(first, "\(sonnet):high")
        viewModel.setClaudeEffortLevel(.low)
        XCTAssertEqual(viewModel.selectedModelRaw, "\(sonnet):low", "Precondition: the pick is in the first chat")
        let second = try await modelOfTheNextChat()
        XCTAssertEqual(second, "\(sonnet):low")

        sourceSession.selectedModelRaw = "\(sonnet):medium"
        for accepted in [false, true] {
            let next = try await modelOfTheNextChat(accepted: accepted)
            XCTAssertEqual(next, "\(sonnet):medium", "accepted: \(accepted)")
        }
    }

    /// A first send copies the source tab's Auto Edit setting to the chat it opens. The approval store
    /// holds the copied setting for the new tab, and the global default doesn't change.
    func testFirstSendStoresTheCopiedAutoEditSettingForTheNewChat() async throws {
        let defaultsKey = "agentModeAutoEditEnabled"
        let previousDefault = UserDefaults.standard.object(forKey: defaultsKey)
        defer {
            if let previousDefault {
                UserDefaults.standard.set(previousDefault, forKey: defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: defaultsKey)
            }
        }
        ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(false)
        let window = try await makeWindow()
        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
        let sourceSession = viewModel.session(for: sourceTabID)
        viewModel.test_setWorkspaceSwitchInFlight(false)
        XCTAssertFalse(sourceSession.autoEditEnabled, "Precondition: the source tab has the setting off.")
        // Turning the setting on in another tab sets the global default that a new tab starts from.
        ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(true)
        let draft = "Edit the readme"
        viewModel.storeDraftText(for: sourceTabID, draft)
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession))
        XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
        var destinationTabID: UUID?
        viewModel.test_submitUserTurnResultOverride = { _, tabID, _ in
            destinationTabID = tabID
            return .submitted
        }
        defer { viewModel.test_submitUserTurnResultOverride = nil }

        let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
            text: draft,
            target: target,
            createAndActivateSessionTab: {
                guard let tabID = await viewModel.createAndActivateSessionTab() else { return nil }
                let newSession = viewModel.session(for: tabID)
                // The subscription sets its ID after it stores the starting value.
                let startingValueStored = await self.waitUntil { newSession.applyEditsApprovalSubscriptionID != nil }
                XCTAssertTrue(startingValueStored, "Precondition: the new tab stored its starting value.")
                XCTAssertTrue(newSession.autoEditEnabled, "Precondition: the new tab started with the global default.")
                return tabID
            }
        )

        XCTAssertEqual(result, .submitted)
        let destinationScope = try viewModel.applyEditsScope(for: XCTUnwrap(destinationTabID))
        let stored = await viewModel.applyEditsApprovalStore.autoEditEnabled(for: destinationScope)
        XCTAssertFalse(stored, "The approval store holds the setting the new chat was given.")
        XCTAssertTrue(ApplyEditsApprovalStore.globalDefaultAutoEditEnabled(), "Copying the setting leaves the global default alone.")
    }

    /// A first send refused because the new chat's tab gained input while the send waited removes
    /// only what the send copied there. The source tab keeps its draft and attachments for a retry.
    func testRefusedFirstSendKeepsInputTheNewChatGainedWhileItWaited() async throws {
        let window = try await makeWindow()
        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
        let sourceSession = viewModel.session(for: sourceTabID)
        viewModel.test_setWorkspaceSwitchInFlight(false)
        let draft = "Review the readme"
        viewModel.storeDraftText(for: sourceTabID, draft)
        viewModel.addPendingTaggedFile(tabID: sourceTabID, relativePath: "README.md")
        let sourceTags = sourceSession.pendingTaggedFileAttachments
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession))
        XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
        var destinationTabID: UUID?
        viewModel.test_beforeFirstSendDecision = {
            guard let destinationTabID else { return }
            viewModel.addPendingTaggedFile(tabID: destinationTabID, relativePath: "Package.swift")
        }
        defer { viewModel.test_beforeFirstSendDecision = nil }
        viewModel.test_submitUserTurnResultOverride = { _, _, _ in
            XCTFail("A refused first send must not submit a turn.")
            return .submitted
        }
        defer { viewModel.test_submitUserTurnResultOverride = nil }

        let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
            text: draft,
            target: target,
            createAndActivateSessionTab: {
                destinationTabID = await viewModel.createAndActivateSessionTab()
                return destinationTabID
            }
        )

        XCTAssertFalse(result.isAcceptedSubmission)
        let destination = try viewModel.session(for: XCTUnwrap(destinationTabID))
        XCTAssertEqual(viewModel.currentTabID, destinationTabID, "Precondition: the new chat's tab stays open.")
        XCTAssertEqual(
            destination.pendingTaggedFileAttachments.map(\.relativePath),
            ["Package.swift"],
            "The new chat keeps the tag added to it and drops the one the send copied."
        )
        XCTAssertEqual(
            viewModel.pendingTaggedFileAttachments,
            destination.pendingTaggedFileAttachments,
            "The new chat's composer shows its session's tags."
        )
        XCTAssertEqual(viewModel.retrieveDraftText(for: sourceTabID), draft)
        XCTAssertEqual(sourceSession.pendingTaggedFileAttachments, sourceTags)
    }

    /// A first send refused once its new chat is open leaves that chat open when the user has typed
    /// there, with the text kept.
    func testRefusedFirstSendKeepsADraftTypedInTheNewChat() async throws {
        let window = try await makeWindow()
        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
        let sourceSession = viewModel.session(for: sourceTabID)
        viewModel.test_setWorkspaceSwitchInFlight(false)
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession))
        XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
        let typedDraft = "Typed in the new chat"
        var destinationTabID: UUID?

        let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
            text: "Review the readme",
            target: target,
            createAndActivateSessionTab: {
                destinationTabID = await viewModel.createAndActivateSessionTab()
                if let destinationTabID {
                    viewModel.storeDraftText(for: destinationTabID, typedDraft)
                }
                // Refuses the send.
                viewModel.test_setWorkspaceSwitchInFlight(true)
                return destinationTabID
            }
        )

        viewModel.test_setWorkspaceSwitchInFlight(false)

        XCTAssertFalse(result.isAcceptedSubmission, "Precondition: the send was refused.")
        let newTabID = try XCTUnwrap(destinationTabID)
        XCTAssertEqual(viewModel.currentTabID, newTabID, "The new chat's tab stays open.")
        XCTAssertEqual(viewModel.retrieveDraftText(for: newTabID), typedDraft)
    }

    /// A workspace switch that starts while a first send waits refuses the send, and the source tab
    /// keeps its draft.
    func testWorkspaceSwitchWhileAFirstSendWaitsRefusesTheSend() async throws {
        let window = try await makeWindow()
        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
        let sourceSession = viewModel.session(for: sourceTabID)
        viewModel.test_setWorkspaceSwitchInFlight(false)
        let draft = "Review the readme"
        viewModel.storeDraftText(for: sourceTabID, draft)
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession))
        XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
        viewModel.test_beforeFirstSendDecision = {
            viewModel.test_setWorkspaceSwitchInFlight(true)
        }
        defer { viewModel.test_beforeFirstSendDecision = nil }
        var submittedTurnCount = 0
        viewModel.test_submitUserTurnResultOverride = { _, _, _ in
            submittedTurnCount += 1
            return .submitted
        }
        defer { viewModel.test_submitUserTurnResultOverride = nil }

        let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
            text: draft,
            target: target,
            createAndActivateSessionTab: { await viewModel.createAndActivateSessionTab() }
        )
        viewModel.test_setWorkspaceSwitchInFlight(false)

        XCTAssertFalse(result.isAcceptedSubmission)
        XCTAssertEqual(submittedTurnCount, 0, "A refused first send submits no turn.")
        XCTAssertEqual(viewModel.retrieveDraftText(for: sourceTabID), draft)
    }

    /// A first send from a worktree-scoped tab returns the attachment refusal without opening an
    /// Agent tab or submitting a turn, and keeps the draft and the tab's scope.
    func testWorktreeScopedTabFirstSendRefusesWithoutCreatingAgentTab() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let manager = window.workspaceManager
        let workspace = try XCTUnwrap(manager.activeWorkspace)
        let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
        let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspace.id })
        let tabIndex = try XCTUnwrap(
            manager.workspaces[workspaceIndex].composeTabs.firstIndex { $0.id == sourceTabID }
        )
        manager.workspaces[workspaceIndex].composeTabs[tabIndex].worktreeScope = .unavailable
        let sourceSession = viewModel.session(for: sourceTabID)
        viewModel.test_setWorkspaceSwitchInFlight(false)
        let draft = "Start an agent on this worktree"
        viewModel.storeDraftText(for: sourceTabID, draft)

        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession))
        XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
        viewModel.test_submitUserTurnResultOverride = { _, _, _ in
            XCTFail("A scoped tab must not submit a turn.")
            return .submitted
        }
        defer { viewModel.test_submitUserTurnResultOverride = nil }
        var createdTabCount = 0

        let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
            text: draft,
            target: target,
            createAndActivateSessionTab: {
                createdTabCount += 1
                return await viewModel.createAndActivateSessionTab()
            }
        )

        XCTAssertEqual(
            result,
            .blocked(message: ComposeTabWorktreeScopeError.agentAttachmentRefused.localizedDescription)
        )
        XCTAssertEqual(createdTabCount, 0)
        let stored = try XCTUnwrap(manager.workspace(withID: workspace.id))
        XCTAssertEqual(stored.composeTabs.map(\.id), workspace.composeTabs.map(\.id))
        let storedTab = try XCTUnwrap(stored.composeTabs.first { $0.id == sourceTabID })
        XCTAssertEqual(storedTab.worktreeScope, .unavailable)
        XCTAssertNil(storedTab.activeAgentSessionID)
        XCTAssertEqual(viewModel.retrieveDraftText(for: sourceTabID), draft)
        XCTAssertNil(sourceSession.activeComposerSubmitAttempt)
    }

    /// A composer send refused during a `/compact` after its tab went to the background leaves that
    /// tab's draft as the user left it, newer typing included, and addresses its notice to that tab.
    func testSendRefusedDuringACompactionInABackgroundTabKeepsTheNewerDraft() async throws {
        let window = try await makeWindow()
        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let tabID = try XCTUnwrap(workspace.activeComposeTabID)
        let session = viewModel.session(for: tabID)
        viewModel.test_setWorkspaceSwitchInFlight(false)
        XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(),
            on: session,
            compareAndSetInWorkspaceID: workspace.id
        ))
        session.hasLoadedPersistedState = true
        session.selectedAgent = .codexExec
        viewModel.storeDraftText(for: tabID, "sent")
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: tabID, session: session))
        XCTAssertEqual(target.route, .existingAgentSession)
        _ = session.acceptCodexCompaction()
        viewModel.test_setCurrentTabIDOverride(UUID())
        defer { viewModel.test_setCurrentTabIDOverride(nil) }
        viewModel.storeDraftText(for: tabID, "sent, and typed after sending")
        var notices: [AgentComposerNotice] = []
        let subscription = viewModel.ui.composer.notices.sink { notices.append($0) }
        defer { subscription.cancel() }

        let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(text: "sent", target: target)

        let refusal = AgentModeViewModel.codexCompactionRefusalMessage
        XCTAssertEqual(result, .blocked(message: refusal))
        XCTAssertEqual(viewModel.retrieveDraftText(for: tabID), "sent, and typed after sending")
        XCTAssertEqual(notices, [AgentComposerNotice(tabID: tabID, message: refusal)])
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertNil(session.unresolvedStartupTicket)
    }

    func testLatchSuppressesRapidSameTabCallbacksButAllowsAnotherTab() throws {
        var latch = AgentComposerSubmissionLatch()
        let firstSession = AgentModeViewModel.TabSession(tabID: UUID())
        let secondSession = AgentModeViewModel.TabSession(tabID: UUID())
        let firstTarget = makeTarget(session: firstSession)
        let secondTarget = makeTarget(session: secondSession)

        let firstAttempt = try XCTUnwrap(latch.begin(target: firstTarget, rawDraftSnapshot: "first"))

        XCTAssertTrue(latch.isLatched(for: firstSession.tabID))
        XCTAssertEqual(latch.activeAttemptID(for: firstSession.tabID), firstAttempt.id)
        XCTAssertNil(latch.begin(target: firstTarget, rawDraftSnapshot: "duplicate"))
        XCTAssertNotNil(latch.begin(target: secondTarget, rawDraftSnapshot: "second"))
    }

    func testMatchingCompletionClearsOnlyUnchangedInput() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        latch.advanceInputRevision()
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "submitted draft")
        )

        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "submitted draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertTrue(effects.shouldClearInput)
        XCTAssertNil(effects.blockedMessage)
        XCTAssertFalse(latch.isLatched(for: session.tabID))
    }

    func testNewerTypingAndDraftRestorationSurviveCompletion() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        latch.advanceInputRevision()
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "submitted draft")
        )

        // A programmatic restoration must advance the same revision even when the
        // resulting text happens to match the submitted text.
        latch.advanceInputRevision()
        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "submitted draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertFalse(effects.shouldClearInput)
    }

    func testTabSwitchPreventsOldCompletionFromClearingCurrentDraft() throws {
        var latch = AgentComposerSubmissionLatch()
        let sourceSession = AgentModeViewModel.TabSession(tabID: UUID())
        let currentSession = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: sourceSession), rawDraftSnapshot: "same text")
        )

        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: currentSession.tabID,
            currentRawDraft: "same text"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertFalse(effects.shouldClearInput)
    }

    func testStaleCompletionCannotReleaseNewerAttempt() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let target = makeTarget(session: session)
        let oldAttempt = try XCTUnwrap(
            latch.begin(target: target, rawDraftSnapshot: "old", attemptID: UUID())
        )
        XCTAssertTrue(latch.cancel(oldAttempt))
        let newAttempt = try XCTUnwrap(
            latch.begin(target: target, rawDraftSnapshot: "new", attemptID: UUID())
        )

        let staleEffects = latch.complete(
            oldAttempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "new"
        )

        XCTAssertEqual(staleEffects, .stale)
        XCTAssertEqual(latch.activeAttemptID(for: session.tabID), newAttempt.id)
    }

    func testBlockedCompletionCannotOverwriteNewerNotice() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "draft")
        )
        latch.advanceNoticeRevision()

        let effects = latch.complete(
            attempt,
            result: .blocked(message: "older notice"),
            currentTabID: session.tabID,
            currentRawDraft: "draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertNil(effects.blockedMessage)
    }

    func testDraftStillHoldsASentTextOnlyAtItsStartOrEnd() {
        let cases: [(label: String, draft: String, sentText: String, expected: Bool)] = [
            ("continued after the text", "Check the diff\nand the tests", " Check the diff\n", true),
            ("continued before it", "First of all, check the diff ", "check the diff", true),
            ("replaced, the text ends a longer word", "eyes", "yes", false),
            ("replaced, the text is in the middle", "say yes now", "yes", false)
        ]
        for (label, draft, sentText, expected) in cases {
            XCTAssertEqual(AgentComposerDraftRestorationReducer.draft(draft, stillHolds: sentText), expected, label)
        }
    }

    private func makeWindow() async throws -> WindowState {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            window.beginClose()
            // Window teardown suppresses UI root unloading while closing.
            await window.workspaceFilesViewModel.unloadAllRootFolders()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
        }
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)

        let workspace = window.workspaceManager.createWorkspace(
            name: "Composer submission \(UUID().uuidString.prefix(8))",
            repoPaths: [FileManager.default.currentDirectoryPath],
            ephemeral: true
        )
        await window.workspaceManager.switchWorkspace(
            to: workspace,
            saveState: false,
            reason: "agentComposerSubmissionAttemptTests"
        )
        let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace)
        return window
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            await Task.yield()
        }
        return true
    }

    private func makeTarget(session: AgentModeViewModel.TabSession) -> AgentComposerSubmitTarget {
        AgentComposerSubmitTarget(
            tabID: session.tabID,
            route: .createAgentSessionFromSourceTab,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session),
            expectedSourceAgentSessionID: nil,
            expectedPersistentBindingIdentity: nil,
            expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: .idle,
            expectedRunID: nil,
            expectedRunAttemptID: nil,
            expectedSubmissionToken: session.composerSubmissionToken,
            expectedInitialStartLocation: .local
        )
    }
}
