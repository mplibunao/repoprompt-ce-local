import Combine
import Foundation
@testable import RepoPromptApp
import XCTest

@MainActor
final class AgentOraclePillRoutingTests: XCTestCase {
    func testExplicitRequestStateRejectsBlankStaleTabAndMismatchedSession() throws {
        let tabID = UUID()
        let otherTabID = UUID()
        let workspaceID = UUID()
        let session = ChatSession(workspaceID: workspaceID, composeTabID: tabID, name: "Exact Session")
        let otherSession = ChatSession(workspaceID: workspaceID, composeTabID: tabID, name: "Other Session")

        XCTAssertNil(
            AgentOraclePillLogic.explicitOpenRequest(
                chatID: "  \n ",
                workspaceID: workspaceID,
                tabID: tabID,
                generation: 1
            )
        )

        let request = try XCTUnwrap(
            AgentOraclePillLogic.explicitOpenRequest(
                chatID: session.id.uuidString.lowercased(),
                workspaceID: workspaceID,
                tabID: tabID,
                generation: 4,
                presentation: .generatedAnswerReadOnly
            )
        )
        XCTAssertEqual(request.presentation, .generatedAnswerReadOnly)
        XCTAssertTrue(
            AgentOraclePillLogic.shouldPresent(
                session: session,
                for: request,
                currentGeneration: 4,
                currentWorkspaceID: workspaceID,
                currentTabID: tabID
            )
        )
        XCTAssertFalse(
            AgentOraclePillLogic.shouldPresent(
                session: session,
                for: request,
                currentGeneration: 5,
                currentWorkspaceID: workspaceID,
                currentTabID: tabID
            )
        )
        XCTAssertNil(AgentOraclePillLogic.reconciledPresentedSessionID(
            currentSessionID: session.id,
            isExplicit: true,
            currentWorkspaceID: UUID(),
            sameTabSessions: [session],
            eligibleSessions: [session],
            streamingSessionIDs: []
        ))
        XCTAssertFalse(
            AgentOraclePillLogic.shouldPresent(
                session: session,
                for: request,
                currentGeneration: 4,
                currentWorkspaceID: workspaceID,
                currentTabID: otherTabID
            )
        )
        XCTAssertFalse(
            AgentOraclePillLogic.shouldPresent(
                session: otherSession,
                for: request,
                currentGeneration: 4,
                currentWorkspaceID: workspaceID,
                currentTabID: tabID
            )
        )
        XCTAssertFalse(
            AgentOraclePillLogic.shouldPresent(
                session: session,
                for: request,
                currentGeneration: 4,
                currentWorkspaceID: UUID(),
                currentTabID: tabID
            )
        )
    }

    func testCompletedOracleHistorySurvivesRunAdvanceWithinSameAgentSession() {
        let workspaceID = UUID()
        let tabID = UUID()
        let agentID = UUID()
        let previousRunID = UUID()
        let nextRunID = UUID()
        let previous = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            agentModeSessionID: agentID,
            agentModeRunID: previousRunID,
            name: "Completed Oracle",
            messages: [StoredMessage(isUser: false, rawText: "Completed answer", sequenceIndex: 0)]
        )
        let otherAgent = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            agentModeSessionID: UUID(),
            agentModeRunID: nextRunID,
            name: "Other agent",
            messages: previous.messages
        )
        let legacy = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            name: "Unowned",
            messages: previous.messages
        )
        let sessions = [otherAgent, previous, legacy]
        let eligible = AgentOraclePillLogic.eligibleSessions(
            sessions: sessions,
            streamingSessionIDs: [],
            liveMessageCount: { _ in nil },
            activeAgentSessionID: agentID,
            activeRunID: nextRunID
        )

        XCTAssertEqual(eligible.map(\.id), [previous.id])
        XCTAssertEqual(
            AgentOraclePillLogic.latestSession(in: eligible, streamingSessionIDs: [])?.id,
            previous.id
        )
        // The popover keeps a finished chat without an owner, although only the agent's own chat is eligible.
        for (shown, expected) in [(previous, previous), (legacy, legacy), (otherAgent, previous)] {
            XCTAssertEqual(AgentOraclePillLogic.reconciledPresentedSessionID(
                currentSessionID: shown.id,
                isExplicit: false,
                currentWorkspaceID: workspaceID,
                sameTabSessions: sessions,
                eligibleSessions: eligible,
                streamingSessionIDs: []
            ), expected.id, shown.name)
        }
    }

    func testCurrentRunOracleDisplacesHistoryOnlyWhenRenderableOrStreaming() {
        let agentID = UUID()
        let runID = UUID()
        let history = ChatSession(
            agentModeSessionID: agentID,
            agentModeRunID: UUID(),
            name: "History",
            messages: [StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 0)]
        )
        let current = ChatSession(
            agentModeSessionID: agentID,
            agentModeRunID: runID,
            name: "Current"
        )

        for (name, streamingIDs, expectedID) in [
            ("empty current run keeps history", Set<UUID>(), history.id),
            ("streaming current run displaces history", Set([current.id]), current.id)
        ] {
            let eligible = AgentOraclePillLogic.eligibleSessions(
                sessions: [history, current],
                streamingSessionIDs: streamingIDs,
                liveMessageCount: { _ in nil },
                activeAgentSessionID: agentID,
                activeRunID: runID
            )
            XCTAssertEqual(eligible.map(\.id), [expectedID], name)
        }

        let eligible = AgentOraclePillLogic.eligibleSessions(
            sessions: [history, current],
            streamingSessionIDs: [],
            liveMessageCount: { $0 == current.id ? 1 : nil },
            activeAgentSessionID: agentID,
            activeRunID: runID
        )
        XCTAssertEqual(eligible.map(\.id), [current.id], "live message count displaces history")
    }

    func testOracleHistoryFallbackPreservesOwnerAndLegacyPrecedence() {
        let agentID = UUID()
        let foreignAgentID = UUID()
        let runID = UUID()
        let unmatchedRunID = UUID()
        let messages = [StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 0)]

        let history = ChatSession(
            agentModeSessionID: agentID,
            agentModeRunID: UUID(),
            name: "History",
            messages: messages
        )
        let runless = ChatSession(
            agentModeSessionID: agentID,
            name: "Runless",
            messages: messages
        )
        let unowned = ChatSession(name: "Unowned", messages: messages)
        let other = ChatSession(
            agentModeSessionID: foreignAgentID,
            agentModeRunID: runID,
            name: "Other",
            messages: messages
        )
        let foreignRunless = ChatSession(
            agentModeSessionID: foreignAgentID,
            name: "Foreign runless",
            messages: messages
        )
        let exact = ChatSession(
            agentModeSessionID: agentID,
            agentModeRunID: runID,
            name: "Exact",
            messages: messages
        )

        let cases: [(name: String, sessions: [ChatSession], agent: UUID?, run: UUID?, expected: [UUID])] = [
            ("runless joins history", [history, runless, unowned, other], agentID, runID, [history.id, runless.id]),
            ("foreign exact does not block unowned", [other, unowned], agentID, runID, [unowned.id]),
            ("foreign exact alone is hidden", [other], agentID, runID, []),
            ("foreign runless does not block unowned", [foreignRunless, unowned], agentID, runID, [unowned.id]),
            ("run-only unmatched falls back to unowned", [history, other, unowned], nil, unmatchedRunID, [unowned.id]),
            ("run-only exact accepts its owner", [history, other, unowned], nil, runID, [other.id]),
            ("agent-only retains history", [history, other, unowned], agentID, nil, [history.id]),
            ("exact precedes every lower bucket", [runless, history, other, unowned, exact], agentID, runID, [exact.id]),
            ("agent-only includes runless and history", [history, runless, other, unowned], agentID, nil, [history.id, runless.id]),
            ("agent-only unowned fallback", [other, unowned], agentID, nil, [unowned.id]),
            ("agent-only foreign isolation", [other], agentID, nil, []),
            ("run-only accepts foreign runless", [history, foreignRunless, unowned], nil, runID, [foreignRunless.id]),
            ("run-only retains all owned runless", [runless, foreignRunless, unowned], nil, runID, [runless.id, foreignRunless.id]),
            ("run-only exact precedes runless", [foreignRunless, other, unowned], nil, runID, [other.id]),
            ("run-only has no arbitrary history fallback", [history, other], nil, unmatchedRunID, [])
        ]

        for item in cases {
            XCTAssertEqual(
                AgentOraclePillLogic.eligibleSessions(
                    sessions: item.sessions,
                    streamingSessionIDs: [],
                    liveMessageCount: { _ in nil },
                    activeAgentSessionID: item.agent,
                    activeRunID: item.run
                ).map(\.id),
                item.expected,
                item.name
            )
        }
    }

    func testMultipleEarlierRunsRetainHistoryAndSelectNewestSavedAnswer() {
        let agentID = UUID()
        let activeRunID = UUID()
        let messages = [StoredMessage(isUser: false, rawText: "Saved answer", sequenceIndex: 0)]
        let histories = [200.0, 300.0, 100.0].map { timestamp in
            ChatSession(
                agentModeSessionID: agentID,
                agentModeRunID: UUID(),
                name: "History \(timestamp)",
                savedAt: Date(timeIntervalSince1970: timestamp),
                messages: messages
            ).listStub()
        }

        let eligible = AgentOraclePillLogic.eligibleSessions(
            sessions: histories,
            streamingSessionIDs: [],
            liveMessageCount: { _ in nil },
            activeAgentSessionID: agentID,
            activeRunID: activeRunID
        )

        XCTAssertEqual(eligible.map(\.id), histories.map(\.id))
        XCTAssertEqual(
            AgentOraclePillLogic.latestSession(in: eligible, streamingSessionIDs: [])?.id,
            histories[1].id
        )
    }

    func testStandardPopoverSurvivesWorkspaceRefreshButClosesOnWorkspaceChange() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let (pill, _) = installGroup(in: fixture)
        let manager = fixture.composition.workspaceManager
        let chat = fixture.oracleViewModel.sessions[0]
        var generation: UInt64 = 1
        let subscription = pill.workspaceChanges.sink { _ in generation += 1 }
        defer { subscription.cancel() }

        let request = try XCTUnwrap(AgentOraclePillLogic.explicitOpenRequest(
            chatID: chat.id.uuidString, workspaceID: fixture.workspace.id, tabID: fixture.tabID, generation: generation
        ))
        manager.activeWorkspace = fixture.workspace
        let choice = pill.resolvedPresentation(chat, for: request, expected: nil, currentGeneration: generation)
        XCTAssertEqual(choice?.anchor.id, chat.id)
        manager.activeWorkspace = nil
        XCTAssertEqual(generation, 2)
    }

    func testTranscriptActionPolicyMatchesPopoverPresentation() {
        let single = ChatSession()
        let ordinary = AgentOraclePill.PopoverPresentation(anchor: single, isExplicit: false, route: .standard)
        let generated = AgentOraclePill.PopoverPresentation(anchor: single, isExplicit: true, route: .generatedAnswerReadOnly)
        XCTAssertEqual(ordinary.actionPolicy(currentSessionID: nil), .standard)
        XCTAssertEqual(ordinary.actionPolicy(currentSessionID: UUID()), .standard)
        XCTAssertEqual(generated.actionPolicy(currentSessionID: single.id), .nonMutating)
    }

    func testExactInMemoryResolutionUsesUUIDOrShortIDInsteadOfLatestSession() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let exact = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Exact Session",
            savedAt: Date(timeIntervalSince1970: 100),
            messages: [StoredMessage(isUser: false, rawText: "exact", sequenceIndex: 0)]
        )
        let newer = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Newer Session",
            savedAt: Date(timeIntervalSince1970: 200),
            messages: [StoredMessage(isUser: false, rawText: "newer", sequenceIndex: 0)]
        )
        fixture.oracleViewModel.sessions = [exact, newer]
        let didLoadExactSessionMessages = await fixture.oracleViewModel.ensureSessionMessagesLoaded(exact.id)
        XCTAssertTrue(didLoadExactSessionMessages)

        XCTAssertEqual(
            AgentOraclePillLogic.latestSession(
                in: fixture.oracleViewModel.sessions(forTabID: fixture.tabID),
                streamingSessionIDs: [newer.id]
            )?.id,
            newer.id
        )

        let byUUID = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: exact.id.uuidString.lowercased(),
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertEqual(byUUID?.id, exact.id)

        let byShortID = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: exact.shortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertEqual(byShortID?.id, exact.id)
        XCTAssertEqual(fixture.oracleViewModel.messagesSnapshot(for: exact.id).count, 1)
    }

    func testExactRouteCannotOpenAnotherAgentsGroupWithoutAnActiveOwner() throws {
        let workspace = UUID()
        let tab = UUID()
        let group = OracleGroupMembership(groupID: UUID(), members: [UUID(), UUID()].map { .init(chatID: $0, modelRaw: "model") })
        let foreign = ChatSession(
            id: group.members[0].chatID, workspaceID: workspace, composeTabID: tab,
            agentModeSessionID: UUID(), agentModeRunID: UUID(), oracleGroup: group
        )
        let request = try XCTUnwrap(AgentOraclePillLogic.explicitOpenRequest(
            chatID: foreign.shortID, workspaceID: workspace, tabID: tab, generation: 1, presentation: .generatedAnswerReadOnly
        ))
        XCTAssertFalse(AgentOraclePillLogic.shouldPresent(
            session: foreign, for: request, currentGeneration: 1, currentWorkspaceID: workspace, currentTabID: tab
        ))
    }

    func testUnownedTabDoesNotOfferAnotherAgentsGroup() {
        let group = OracleGroupMembership(groupID: UUID(), members: [UUID(), UUID()].map { .init(chatID: $0, modelRaw: "model") })
        let foreign = ChatSession(id: group.members[0].chatID, agentModeSessionID: UUID(), agentModeRunID: UUID(), oracleGroup: group)
        let single = ChatSession()
        let eligible = AgentOraclePillLogic.eligibleSessions(
            sessions: [single, foreign], streamingSessionIDs: [foreign.id], liveMessageCount: { _ in 1 }
        )
        XCTAssertEqual(eligible.map(\.id), [single.id])
    }

    private func installGroup(in fixture: Fixture) -> (AgentOraclePill, OracleGroupMembership) {
        let agent = UUID()
        let run = UUID()
        let group = OracleGroupMembership(groupID: UUID(), members: [AIModel.gpt54.rawValue, "model 2", "model 3"].map {
            .init(chatID: UUID(), modelRaw: $0)
        })
        fixture.oracleViewModel.sessions = group.members.map { member in
            ChatSession(
                id: member.chatID, workspaceID: fixture.workspace.id, composeTabID: fixture.tabID,
                agentModeSessionID: agent, agentModeRunID: run,
                messages: [StoredMessage(isUser: false, rawText: "answer", modelName: "answered")], oracleGroup: group
            )
        }
        let pill = AgentOraclePill(
            oracleViewModel: fixture.oracleViewModel, windowID: 1, currentTabID: fixture.tabID,
            activeAgentSessionID: agent, activeRunID: UUID()
        )
        return (pill, group)
    }

    func testLaneChoiceKeepsTheRouteAndOnlyTheCurrentChatCanMutate() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, _) = installGroup(in: fixture)
        let primary = oracle.sessions[0]
        let sibling = oracle.sessions[1]
        oracle.currentSessionID = primary.id
        let request = try XCTUnwrap(AgentOraclePillLogic.explicitOpenRequest(
            chatID: sibling.id.uuidString, workspaceID: fixture.workspace.id, tabID: fixture.tabID, generation: 2
        ))
        let initial = AgentOraclePill.PopoverPresentation(anchor: primary, isExplicit: true, route: .standard)
        let choice = try XCTUnwrap(pill.resolvedPresentation(sibling, for: request, expected: initial, currentGeneration: 2))
        XCTAssertEqual(pill.presentedSession(for: choice)?.id, sibling.id)
        XCTAssertFalse(choice.actionPolicy(currentSessionID: oracle.currentSessionID).allowsMutatingActions)
        XCTAssertTrue(choice.actionPolicy(currentSessionID: sibling.id).allowsMutatingActions)
        XCTAssertNil(pill.resolvedPresentation(sibling, for: request, expected: initial, currentGeneration: 3))
        oracle.sessions[1].agentModeRunID = UUID()
        XCTAssertEqual(pill.presentedSession(for: choice)?.id, sibling.id, "A new run that continues the group leaves it open")
        oracle.sessions[1].agentModeSessionID = UUID()
        XCTAssertNil(pill.resolvedPresentation(oracle.sessions[1], for: request, expected: initial, currentGeneration: 2))
        XCTAssertNil(pill.presentedSession(for: choice))
    }

    func testUnreadableOracleChatOpensTheNextAnswerOrKeepsTheCurrentOne() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        let file = try await oracle.chatData.saveChatSession(oracle.sessions[0], for: fixture.workspace)
        oracle.sessions[0] = oracle.sessions[0].listStub()
        oracle.sessions[0].fileURL = file
        try FileManager.default.removeItem(at: file)

        func request(_ index: Int, generation: UInt64) -> AgentOraclePillLogic.ExplicitOpenRequest {
            .init(
                generation: generation,
                workspaceID: fixture.workspace.id,
                tabID: fixture.tabID,
                chatID: group.members[index].chatID.uuidString,
                presentation: .standard
            )
        }

        let first = AgentOraclePill.PopoverPresentation(anchor: oracle.sessions[0], isExplicit: false, route: .standard)
        let opened = await pill.loadPresentation(for: request(0, generation: 1), expected: first, currentGeneration: 1)
        XCTAssertEqual(opened?.anchor.id, group.members[1].chatID)
        XCTAssertEqual(oracle.messagesSnapshot(for: opened?.anchor.id).map(\.content), ["answer"])
        XCTAssertEqual(opened?.loadError, "Couldn't load the chat with \(AIModel.gpt54.displayName) (Oracle 1).")

        let current = await pill.loadPresentation(for: request(2, generation: 2), expected: opened, currentGeneration: 2)
        XCTAssertEqual(current?.anchor.id, group.members[2].chatID)
        XCTAssertNil(current?.loadError)

        let missing = request(0, generation: 3)
        let kept = await pill.loadPresentation(for: missing, expected: current, currentGeneration: 3)
        XCTAssertEqual(kept?.anchor.id, group.members[2].chatID)
        XCTAssertEqual(kept?.loadError, opened?.loadError)

        let stale = await pill.loadPresentation(for: missing, expected: current, currentGeneration: 4)
        XCTAssertNil(stale)

        let link = try XCTUnwrap(AgentOraclePillLogic.explicitOpenRequest(
            chatID: first.anchor.shortID, workspaceID: fixture.workspace.id, tabID: fixture.tabID, generation: 4
        ))
        let target = AgentOraclePill.PopoverPresentation(anchor: first.anchor, isExplicit: true, route: .standard)
        let linked = await pill.loadPresentation(for: link, expected: target, currentGeneration: 4)
        XCTAssertEqual(linked?.anchor.id, first.anchor.id)
        XCTAssertEqual(linked?.loadError, opened?.loadError)
    }

    func testOpenEditCannotRewriteTheForkOrReadOnlyHistory() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (_, group) = installGroup(in: fixture)
        let primary = group.members[0].chatID
        let question = StoredMessage(isUser: true, rawText: "Question", sequenceIndex: 0)
        let answer = StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 1)
        oracle.sessions[0].messages = [question, answer]
        // Without an agent, the fork becomes the active chat.
        oracle.sessions[0].agentModeSessionID = nil
        oracle.sessions[0].agentModeRunID = nil
        await oracle.switchToSession(primary)
        let edit = MessageBubble.Edit(sessionID: primary, messageID: question.id, text: "Replacement")
        await oracle.forkChatSession(from: answer.id, in: primary)
        let fork = try XCTUnwrap(oracle.currentSessionID)
        XCTAssertNotEqual(fork, primary)
        let ids = [question.id, answer.id]
        XCTAssertEqual(oracle.messagesSnapshot(for: fork).map(\.id), ids)

        await edit.submit(to: oracle, policy: .standard)
        XCTAssertEqual(oracle.messagesSnapshot(for: fork).map(\.id), ids)
        await oracle.switchToSession(primary)
        await edit.submit(to: oracle, policy: .nonMutating)
        XCTAssertEqual(oracle.messagesSnapshot(for: primary).map(\.id), ids)
        await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
    }

    func testMenuKeepsAnEmptiedChatWhileItIsShownAndOneEntryForItsGroup() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        let other = ChatSession(
            workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, agentModeSessionID: pill.activeAgentSessionID,
            savedAt: .distantPast, messages: oracle.sessions[0].messages
        )
        oracle.sessions.append(other)
        let ids = group.members.map(\.chatID)
        XCTAssertEqual(pill.menuSessions(showing: other).map(\.id), [ids[0], other.id])

        // The primary's messages are deleted.
        oracle.sessions[0].messages = []
        for (shown, entry) in [(0, 0), (1, 1), (2, 1)] {
            XCTAssertEqual(pill.menuSessions(showing: oracle.sessions[shown]).map(\.id), [ids[entry], other.id])
        }
    }

    func testForkOfAnAgentsChatOpensInThePopoverAndJoinsItsMenu() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        let primary = group.members[0].chatID
        let answer = oracle.sessions[0].messages[0]
        // The pill offers only the current run's chat.
        let current = ChatSession(
            workspaceID: fixture.workspace.id, composeTabID: fixture.tabID,
            agentModeSessionID: pill.activeAgentSessionID, agentModeRunID: pill.activeRunID,
            savedAt: .distantPast, messages: [answer]
        )
        oracle.sessions.append(current)
        await oracle.switchToSession(primary)
        var route: AgentOraclePopoverRoute?
        let routes = NotificationCenter.default.publisher(for: .showAgentOraclePopover).sink {
            route = AgentOraclePopoverRoute(notificationUserInfo: $0.userInfo)
        }
        defer { routes.cancel() }

        let forked = await oracle.forkChatSession(from: answer.id, in: primary)
        let fork = try XCTUnwrap(forked)
        oracle.showForkInPopover(fork)
        let opened = try XCTUnwrap(route)
        XCTAssertEqual(opened.windowID, fixture.composition.promptManager.windowID)
        let request = try XCTUnwrap(AgentOraclePillLogic.explicitOpenRequest(
            chatID: opened.chatID, workspaceID: opened.workspaceID, tabID: opened.tabID, generation: 1
        ))
        let choice = await pill.loadPresentation(for: request, expected: nil, currentGeneration: 1)
        XCTAssertEqual(choice.flatMap { pill.presentedSession(for: $0) }?.id, fork)
        XCTAssertEqual(pill.menuSessions(showing: current).map(\.id), [fork, primary, current.id])

        route = nil
        oracle.sessions[0].agentModeSessionID = nil
        oracle.sessions[0].agentModeRunID = nil
        let unowned = await oracle.forkChatSession(from: answer.id, in: primary)
        XCTAssertEqual(oracle.currentSessionID, unowned)
        oracle.showForkInPopover(unowned)
        XCTAssertNil(route)
        await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
    }

    func testGeneratedAnswerKeepsItsUnownedLanesWhenAnAgentAnswers() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        for i in oracle.sessions.indices {
            oracle.sessions[i].agentModeSessionID = nil
            oracle.sessions[i].agentModeRunID = nil
        }
        let initial = AgentOraclePill.PopoverPresentation(anchor: oracle.sessions[0], isExplicit: true, route: .generatedAnswerReadOnly)
        oracle.sessions.append(ChatSession(
            workspaceID: fixture.workspace.id, composeTabID: fixture.tabID,
            agentModeSessionID: pill.activeAgentSessionID, agentModeRunID: pill.activeRunID, messages: initial.anchor.messages
        ))
        XCTAssertEqual(pill.pillLabel, "Oracle")
        let sibling = oracle.sessions[2]
        let request = try XCTUnwrap(AgentOraclePillLogic.explicitOpenRequest(
            chatID: sibling.id.uuidString, workspaceID: fixture.workspace.id, tabID: fixture.tabID, generation: 2
        ))
        let choice = try XCTUnwrap(pill.resolvedPresentation(sibling, for: request, expected: initial, currentGeneration: 2))
        let selected = try XCTUnwrap(pill.presentedSession(for: choice))
        XCTAssertEqual(pill.laneButtons(for: selected.id).lanes.map(\.id), group.members.map(\.chatID))
        XCTAssertFalse(choice.actionPolicy(currentSessionID: selected.id).allowsMutatingActions)
    }

    func testPillCountsTheLatestRosterButOffersOnlyLanesFromTheSameSessionAndGroup() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        let buttons = pill.laneButtons(for: group.members[0].chatID)
        let original = oracle.sessions[1]
        XCTAssertEqual(buttons.lanes.map(\.id), group.members.map(\.chatID))
        for field in [\ChatSession.workspaceID, \.composeTabID, \.agentModeSessionID] {
            oracle.sessions[1] = original
            oracle.sessions[1][keyPath: field] = UUID()
            XCTAssertEqual(buttons.lanes.map(\.name), ["Oracle 1", "Oracle 3"], "\(field)")
        }
        oracle.sessions[1] = original
        oracle.sessions[1].oracleGroup = .init(groupID: group.groupID, members: group.members.reversed())
        XCTAssertEqual(buttons.lanes.map(\.name), ["Oracle 1", "Oracle 3"])
        XCTAssertEqual(pill.pillLabel, "Oracles · 3")
        oracle.sessions[0].agentModeSessionID = UUID()
        XCTAssertTrue(buttons.lanes.isEmpty)

        var single = original
        single.oracleGroup = nil
        single.savedAt = .distantFuture
        oracle.sessions[1] = single
        XCTAssertEqual(pill.pillLabel, "Oracle")
        XCTAssertTrue(pill.laneButtons(for: single.id).lanes.isEmpty)
        single.workspaceID = nil
        oracle.sessions[1] = single
        let legacy = AgentOraclePill.PopoverPresentation(anchor: single, isExplicit: false, route: .standard)
        XCTAssertEqual(pill.presentedSession(for: legacy)?.id, single.id)

        oracle.sessions[0].agentModeSessionID = original.agentModeSessionID
        oracle.sessions[0].agentModeRunID = nil
        XCTAssertEqual(buttons.lanes.map(\.name), ["Oracle 1", "Oracle 3"])
        oracle.sessions[0].agentModeSessionID = nil
        oracle.sessions[2].agentModeRunID = nil
        XCTAssertEqual(buttons.lanes.map(\.name), ["Oracle 1"])
        oracle.sessions[2].agentModeSessionID = nil
        XCTAssertEqual(buttons.lanes.map(\.name), ["Oracle 1", "Oracle 3"])
    }

    func testDiscardingSessionsRetiresOnlyFullySavedInactiveTurns() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (_, group) = installGroup(in: fixture)
        let turn = UUID()
        oracle.latestOracleTurnIDs[group.groupID] = turn
        var chats = oracle.sessions
        for index in chats.indices {
            chats[index].agentModeSessionID = nil
            chats[index].agentModeRunID = nil
            chats[index].oracleLaneOutcome = .init(turnID: turn, status: .completed, message: nil, answerMessageID: nil)
            chats[index].fileURL = try await oracle.chatData.saveChatSession(chats[index], for: fixture.workspace)
        }
        oracle.sessions = chats

        oracle.answeringOracleLanes[group.groupID] = []
        await oracle.loadSessionsFromWorkspace()
        XCTAssertEqual(oracle.latestOracleTurnIDs[group.groupID], turn)

        oracle.answeringOracleLanes[group.groupID] = nil
        let index = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == chats[1].id })
        oracle.sessions[index].oracleLaneOutcome = nil
        await oracle.loadSessionsFromWorkspace()
        XCTAssertEqual(oracle.latestOracleTurnIDs[group.groupID], turn)

        let otherWriter = ChatDataService()
        func answerInAnotherWindow() async throws -> UUID {
            let turn = UUID()
            for index in chats.indices {
                chats[index].oracleLaneOutcome = .init(turnID: turn, status: .completed, message: nil, answerMessageID: nil)
                chats[index].messages.append(StoredMessage(
                    isUser: false, rawText: "\(turn) \(index)", sequenceIndex: chats[index].messages.count
                ))
                _ = try await otherWriter.saveChatSession(chats[index], for: fixture.workspace)
            }
            return turn
        }
        func shownTurns() -> [UUID?] {
            chats.map { chat in oracle.sessions.first { $0.id == chat.id }.flatMap(oracle.latestOracleLaneOutcome)?.turnID }
        }
        var newer = try await answerInAnotherWindow()
        await oracle.loadSessionsFromWorkspace()
        XCTAssertEqual(shownTurns(), [newer, newer, newer])

        // An agent can read each chat by its ID instead. The first one is loaded or only listed.
        for isLoaded in [true, false] {
            oracle.latestOracleTurnIDs[group.groupID] = newer
            if isLoaded {
                await oracle.ensureSessionMessagesLoaded(chats[0].id)
            }
            newer = try await answerInAnotherWindow()
            for (index, chat) in chats.enumerated() {
                let log = try await oracle.tool_oracleChatLog(args: ["chat_id": .string(chat.id.uuidString)], tabID: fixture.tabID)
                XCTAssertEqual(log["messages"]?.arrayValue?.last?.objectValue?["text"]?.stringValue, "\(newer) \(index)", "loaded: \(isLoaded)")
            }
            XCTAssertEqual(shownTurns(), [newer, newer, newer], "loaded: \(isLoaded)")
            await oracle.loadSessionsFromWorkspace()
            XCTAssertEqual(shownTurns(), [newer, newer, newer], "loaded: \(isLoaded)")
        }
    }

    func testRestartRequiresAgreementAndUsesTheAnswerModelRatherThanALaterMessage() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        let buttons = pill.laneButtons(for: group.members[0].chatID)
        let turn = UUID()
        let answer = oracle.sessions[0].messages[0]
        oracle.sessions[0].messages.append(StoredMessage(isUser: false, rawText: "later", sequenceIndex: 1, modelName: "later"))
        oracle.sessions[0].oracleLaneOutcome = .init(turnID: turn, status: .completed, message: nil, answerMessageID: answer.id)
        oracle.sessions[1].oracleLaneOutcome = .init(turnID: turn, status: .failed, message: "offline", answerMessageID: UUID())
        XCTAssertEqual(buttons.lanes.map(\.status), Array(repeating: "No result saved", count: 3))
        oracle.sessions[2].oracleLaneOutcome = .init(turnID: UUID(), status: .cancelled, message: nil, answerMessageID: nil)
        XCTAssertEqual(buttons.lanes.map(\.status), Array(repeating: "No result saved", count: 3))
        XCTAssertEqual(buttons.lanes.first?.model, AIModel.gpt54.displayName)
        oracle.sessions[2].oracleLaneOutcome = .init(turnID: turn, status: .cancelled, message: nil, answerMessageID: nil)
        XCTAssertEqual(buttons.lanes.map(\.status), ["completed", "failed: offline", "cancelled"])
        XCTAssertEqual(buttons.lanes.map(\.model), ["answered", "model 2", "model 3"])
        oracle.sessions[0] = oracle.sessions[0].listStub()
        XCTAssertEqual(buttons.lanes.first?.model, AIModel.gpt54.displayName)
    }

    func testLanesWaitForTheirSiblingsAndTheFinalSaveBeforeShowingResults() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        let ids = group.members.map(\.chatID)
        let buttons = pill.laneButtons(for: ids[0])
        oracle.pinOracleGroup(group)
        for id in ids {
            await oracle.ensureSessionMessagesLoaded(id)
        }
        oracle.sessions[1].oracleLaneOutcome = .init(turnID: UUID(), status: .completed, message: nil, answerMessageID: nil)
        let firstFinished = expectation(description: "Only the last lane is answering")
        let observation = oracle.$answeringOracleLanes.first { $0[group.groupID] == [ids[2]] }.sink { _ in firstFinished.fulfill() }
        defer { observation.cancel() }
        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            try await oracle.runOracleGroup(membership: group, turnID: UUID()) { member, started in
                if member.chatID == ids[2] {
                    for await _ in gate.stream {}
                }
                if member.chatID != ids[1] {
                    let message = try XCTUnwrap(oracle.messagesSnapshot(for: member.chatID).first)
                    await started(message.id)
                }
                return "answer"
            }
        }
        await fulfillment(of: [firstFinished], timeout: 5)
        let chosen = AgentOraclePill.PopoverPresentation(anchor: oracle.sessions[1], isExplicit: true, route: .standard)
        XCTAssertEqual(pill.presentedSession(for: chosen)?.id, ids[1])
        let waiting = "Settled · awaiting group"
        XCTAssertEqual(buttons.lanes.map(\.status), [waiting, waiting, "answering"])
        gate.continuation.finish()
        let turn = try await task.value
        _ = await oracle.settleOracleGroup(turn, notify: { _ in }) { snapshot in
            XCTAssertEqual(buttons.lanes.map(\.status), [waiting, waiting, waiting])
            return fixture.storageRoot.appendingPathComponent(snapshot.id.uuidString)
        }
        XCTAssertEqual(buttons.lanes.map(\.status), ["completed", "No result saved", "completed"])
        XCTAssertEqual(pill.presentedSession(for: chosen)?.id, ids[1])
    }

    func testLanesCancelledBeforeStartingAreNotAnsweringDuringSettlement() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        oracle.pinOracleGroup(group)
        let task = Task { @MainActor in
            try await oracle.runOracleGroup(membership: group, turnID: UUID()) { _, _ in
                XCTFail("A cancelled lane started")
                return nil
            }
        }
        task.cancel()
        let turn = try await task.value
        let buttons = pill.laneButtons(for: group.members[0].chatID)
        XCTAssertEqual(buttons.lanes.map(\.status), Array(repeating: "Settled · awaiting group", count: 3))
        _ = await oracle.settleOracleGroup(turn, notify: { _ in })
        XCTAssertEqual(buttons.lanes.map(\.status), Array(repeating: "No result saved", count: 3))
    }

    func testLatestLaneOpensThePrimaryEvenWhenOnlyItsSiblingIsStreaming() {
        let ids = [UUID(), UUID()]
        let group = OracleGroupMembership(groupID: UUID(), members: ids.map { .init(chatID: $0, modelRaw: "model") })
        let primary = ChatSession(id: ids[0], name: "Main", oracleGroup: group)
        let other = ChatSession(id: ids[1], name: "Other", savedAt: primary.savedAt.addingTimeInterval(1), oracleGroup: group)
        let chats = [primary, other]
        XCTAssertEqual(AgentOraclePillLogic.latestSession(in: chats, streamingSessionIDs: [])?.id, primary.id)
        XCTAssertEqual(AgentOraclePillLogic.latestStreamingSession(in: chats, streamingSessionIDs: [other.id])?.id, primary.id)
    }

    func testRunningUnownedChatsJoinTheAgentsOwnButItsRunningCardPrefersItsOwn() {
        let agent = UUID()
        let run = UUID()
        let answer = [StoredMessage(isUser: false, rawText: "Answer")]
        let group = OracleGroupMembership(groupID: UUID(), members: [UUID(), UUID()].map { .init(chatID: $0, modelRaw: "model") })
        let primary = ChatSession(id: group.members[0].chatID, name: "Finished primary", messages: answer, oracleGroup: group)
        let sibling = ChatSession(id: group.members[1].chatID, name: "Running sibling", oracleGroup: group)
        let finished = ChatSession(name: "Finished", messages: answer)
        let otherAgent = ChatSession(agentModeSessionID: UUID(), agentModeRunID: UUID(), name: "Other agent")
        let otherRun = ChatSession(agentModeRunID: UUID(), name: "Other run")
        let streaming = Set([sibling, otherAgent, otherRun].map(\.id))

        let cases: [(name: String, agent: UUID?, historyRun: UUID?)] = [
            ("this run's chat", agent, run),
            ("an earlier run's chat", agent, UUID()),
            ("a chat without a run", nil, nil)
        ]
        for item in cases {
            let own = ChatSession(agentModeSessionID: agent, agentModeRunID: item.historyRun, name: "Own", savedAt: .distantPast, messages: answer)
            func eligibleSessions(streaming: Set<UUID>) -> [ChatSession] {
                AgentOraclePillLogic.eligibleSessions(
                    sessions: [primary, finished, own, otherAgent, sibling, otherRun],
                    streamingSessionIDs: streaming,
                    liveMessageCount: { _ in nil },
                    activeAgentSessionID: item.agent,
                    activeRunID: run
                )
            }
            let eligible = eligibleSessions(streaming: streaming)
            XCTAssertEqual(eligible.map(\.name), ["Own", "Finished primary", "Running sibling"], item.name)
            XCTAssertNil(AgentOraclePillLogic.runningCardSession(in: eligible, streamingSessionIDs: streaming), item.name)
            // While the agent's chat and a client's newer one both run, the pill opens the client's, and a click on the
            // agent's running card opens the agent's.
            let bothStreaming = streaming.union([own.id])
            let bothEligible = eligibleSessions(streaming: bothStreaming)
            XCTAssertEqual(
                AgentOraclePillLogic.latestSession(in: bothEligible, streamingSessionIDs: bothStreaming)?.id, primary.id, item.name
            )
            XCTAssertEqual(
                AgentOraclePillLogic.runningCardSession(in: bothEligible, streamingSessionIDs: bothStreaming)?.id, own.id, item.name
            )
        }
        XCTAssertEqual(
            AgentOraclePillLogic.runningCardSession(in: [primary, sibling], streamingSessionIDs: streaming)?.id, primary.id, "No chat of the agent"
        )
    }

    func testLatestStreamingSessionDoesNotFallbackToStaleCompletedSession() {
        let workspaceID = UUID()
        let tabID = UUID()
        let olderStreaming = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            name: "Older Streaming",
            savedAt: Date(timeIntervalSince1970: 100)
        )
        let staleCompleted = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            name: "Stale Completed",
            savedAt: Date(timeIntervalSince1970: 300)
        )
        let newerStreaming = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            name: "Newer Streaming",
            savedAt: Date(timeIntervalSince1970: 200)
        )
        let sessions = [olderStreaming, staleCompleted, newerStreaming]

        XCTAssertEqual(
            AgentOraclePillLogic.latestSession(
                in: sessions,
                streamingSessionIDs: [olderStreaming.id, newerStreaming.id]
            )?.id,
            newerStreaming.id
        )
        XCTAssertEqual(
            AgentOraclePillLogic.latestStreamingSession(
                in: sessions,
                streamingSessionIDs: [olderStreaming.id, newerStreaming.id]
            )?.id,
            newerStreaming.id
        )
        XCTAssertNil(AgentOraclePillLogic.latestStreamingSession(
            in: sessions,
            streamingSessionIDs: []
        ))
        XCTAssertEqual(
            AgentOraclePillLogic.latestSession(
                in: sessions,
                streamingSessionIDs: []
            )?.id,
            staleCompleted.id
        )
    }

    func testExactLinkRestoresOnlyMatchingLaneHeadersPastTheHistoryLimit() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let oracle = fixture.oracleViewModel
        let (pill, group) = installGroup(in: fixture)
        let previousLimit = UserDefaults.standard.object(forKey: "chatHistoryLimit")
        defer { UserDefaults.standard.set(previousLimit, forKey: "chatHistoryLimit") }
        UserDefaults.standard.set(ChatHistoryLimit.fifty.rawValue, forKey: "chatHistoryLimit")
        let turn = UUID()
        var chats = oracle.sessions
        for index in chats.indices {
            chats[index].oracleLaneOutcome = .init(turnID: turn, status: .completed, message: nil, answerMessageID: chats[index].messages[0].id)
            let url = try await oracle.chatData.saveChatSession(chats[index], for: fixture.workspace)
            try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path)
        }
        for _ in 0 ..< ChatHistoryLimit.fifty.rawValue {
            _ = try await oracle.chatData.saveChatSession(ChatSession(composeTabID: fixture.tabID), for: fixture.workspace)
        }
        await oracle.loadSessionsFromWorkspace()
        XCTAssertFalse(oracle.sessions.contains { $0.oracleGroup == group })
        let linked = chats[1]
        let target = await oracle.resolveExactSessionForPopover(chatID: linked.shortID, workspaceID: fixture.workspace.id, tabID: fixture.tabID)
        XCTAssertEqual(target?.messages.map(\.id), linked.messages.map(\.id))
        let buttons = pill.laneButtons(for: linked.id)
        XCTAssertEqual(buttons.lanes.map(\.id), chats.map(\.id))
        XCTAssertEqual(buttons.lanes.map(\.status), ["completed", "completed", "completed"])
        XCTAssertEqual(oracle.sessions.filter(\.isListStub).filter { $0.oracleGroup == group }.count, 2)

        await oracle.loadSessionsFromWorkspace()
        chats[0].agentModeSessionID = UUID()
        _ = try await oracle.chatData.saveChatSession(chats[0], for: fixture.workspace)
        _ = await oracle.resolveExactSessionForPopover(chatID: linked.id.uuidString, workspaceID: fixture.workspace.id, tabID: fixture.tabID)
        XCTAssertFalse(oracle.sessions.contains { $0.id == chats[0].id })
        XCTAssertEqual(buttons.lanes.map(\.id), [linked.id, chats[2].id])
    }

    func testExactPersistedResolutionHydratesAndRegistersUUIDAndShortID() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let persisted = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Persisted Exact Session",
            savedAt: Date(timeIntervalSince1970: 100),
            messages: [StoredMessage(isUser: false, rawText: "persisted", sequenceIndex: 0)]
        )
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(
            persisted,
            for: fixture.workspace
        )
        let distractor = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Newer Distractor",
            savedAt: Date(timeIntervalSince1970: 300),
            messages: [StoredMessage(isUser: false, rawText: "distractor", sequenceIndex: 0)]
        )
        let oracle = fixture.oracleViewModel
        let manager = fixture.composition.workspaceManager
        oracle.sessions = [distractor]
        await oracle.switchToSession(distractor.id)
        oracle.storeDraftText(for: distractor.id, "Draft")
        var tab = try XCTUnwrap(manager.composeTab(with: fixture.tabID))
        tab.selection = StoredSelection(selectedPaths: [fixture.storageRoot.appendingPathComponent("Selected.swift").path])
        manager.updateComposeTabStoredOnly(tab)
        let cancelled = Task { @MainActor in
            await oracle.resolveExactSessionForPopover(chatID: persisted.shortID, workspaceID: fixture.workspace.id, tabID: fixture.tabID)
        }
        cancelled.cancel()
        let result = await cancelled.value
        XCTAssertNil(result)
        XCTAssertNil(oracle.resolveSession(id: persisted.shortID))

        for id in [persisted.shortID, persisted.id.uuidString.lowercased()] {
            oracle.sessions = [distractor]
            let opened = await oracle.resolveExactSessionForPopover(chatID: id, workspaceID: fixture.workspace.id, tabID: fixture.tabID)
            XCTAssertEqual(opened?.id, persisted.id, id)
            XCTAssertEqual(oracle.resolveSession(id: id)?.messages.map(\.rawText), ["persisted"], id)
            XCTAssertEqual(oracle.messagesSnapshot(for: persisted.id).map(\.content), ["persisted"], id)
            XCTAssertEqual(oracle.currentSessionID, distractor.id)
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), distractor.id)
            XCTAssertEqual(oracle.retrieveDraftText(for: distractor.id), "Draft")
            XCTAssertEqual(manager.composeTab(with: fixture.tabID)?.selection, tab.selection)
        }

        let collidingShortID = "shared-oracle-chat"
        let persistedCollision = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Persisted Collision",
            messages: [StoredMessage(isUser: false, rawText: "same-tab collision", sequenceIndex: 0)],
            shortID: collidingShortID
        )
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(
            persistedCollision,
            for: fixture.workspace
        )
        let wrongTabCollision = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.otherTabID,
            name: "Wrong Tab Collision",
            messages: [StoredMessage(isUser: false, rawText: "wrong-tab collision", sequenceIndex: 0)],
            shortID: collidingShortID
        )
        fixture.oracleViewModel.sessions = [distractor, wrongTabCollision]

        let collisionResult = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: collidingShortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertEqual(collisionResult?.id, persistedCollision.id)
        XCTAssertEqual(collisionResult?.composeTabID, fixture.tabID)
    }

    func testExactPersistedResolutionRejectsWrongTabAndUnknownWithoutLatestFallback() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let wrongTab = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.otherTabID,
            name: "Wrong Tab Session",
            messages: [StoredMessage(isUser: false, rawText: "wrong tab", sequenceIndex: 0)]
        )
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(
            wrongTab,
            for: fixture.workspace
        )
        let latest = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Latest Session",
            savedAt: Date(timeIntervalSince1970: 500),
            messages: [StoredMessage(isUser: false, rawText: "latest", sequenceIndex: 0)]
        )
        fixture.oracleViewModel.sessions = [latest]

        let wrongTabResult = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: wrongTab.shortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(wrongTabResult)

        let unknownResult = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: UUID().uuidString,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(unknownResult)
        XCTAssertEqual(fixture.oracleViewModel.sessions.map(\.id), [latest.id])

        let persistedBeforeReassignment = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Reassigned Session",
            messages: [StoredMessage(isUser: false, rawText: "persisted tab", sequenceIndex: 0)]
        )
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(
            persistedBeforeReassignment,
            for: fixture.workspace
        )
        var reassignedInMemory = persistedBeforeReassignment
        reassignedInMemory.composeTabID = fixture.otherTabID
        fixture.oracleViewModel.sessions = [latest, reassignedInMemory]

        let staleDiskResult = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: persistedBeforeReassignment.shortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(staleDiskResult)
        XCTAssertEqual(
            fixture.oracleViewModel.sessions.first(where: { $0.id == persistedBeforeReassignment.id })?.composeTabID,
            fixture.otherTabID
        )
    }

    func testExactResolutionRejectsSameTabShortIDCollisionsInMemoryAndOnDisk() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let sharedShortID = "same-tab-collision"
        let first = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "First Collision",
            messages: [StoredMessage(isUser: false, rawText: "first", sequenceIndex: 0)],
            shortID: sharedShortID
        )
        let second = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Second Collision",
            messages: [StoredMessage(isUser: false, rawText: "second", sequenceIndex: 0)],
            shortID: sharedShortID
        )

        fixture.oracleViewModel.sessions = [first, second]
        let inMemoryCollision = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: sharedShortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(inMemoryCollision)

        _ = try await fixture.oracleViewModel.chatData.saveChatSession(first, for: fixture.workspace)
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(second, for: fixture.workspace)
        fixture.oracleViewModel.sessions = [first]
        let mixedCollision = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: sharedShortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(mixedCollision)

        fixture.oracleViewModel.sessions = []
        let persistedCollision = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: sharedShortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(persistedCollision)
    }

    func testExactResolutionRejectsWorkspaceMismatch() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let session = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Workspace Bound",
            messages: [StoredMessage(isUser: false, rawText: "workspace", sequenceIndex: 0)]
        )
        fixture.oracleViewModel.sessions = [session]

        let wrongWorkspace = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: session.shortID,
            workspaceID: UUID(),
            tabID: fixture.tabID
        )
        XCTAssertNil(wrongWorkspace)
    }

    #if DEBUG
        private func installStreams(in fixture: Fixture, models: [AIModel]) -> [AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] {
            fixture.composition.apiSettingsViewModel.isOpenAIKeyValid = true
            let streams = models.map { _ in AsyncThrowingStream<ChatStreamOutput, Error>.makeStream() }
            fixture.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { _, model in
                let index = try XCTUnwrap(models.firstIndex { $0.rawValue == model.rawValue })
                return (UUID(), streams[index].stream)
            }
            return streams.map(\.continuation)
        }

        func testOpenEditCannotInterruptANewQuery() async throws {
            let fixture = try await makeFixture()
            defer { fixture.cleanup() }
            let oracle = fixture.oracleViewModel
            let (_, group) = installGroup(in: fixture)
            let primary = group.members[0].chatID
            let question = StoredMessage(isUser: true, rawText: "Original")
            oracle.sessions[0].messages = [question]
            await oracle.switchToSession(primary)
            let edit = MessageBubble.Edit(sessionID: primary, messageID: question.id, text: "Replacement")
            let model = AIModel.openaiCustom(name: "Streaming")
            let streams = installStreams(in: fixture, models: [model])
            defer { streams.forEach { $0.finish() } }
            await oracle.sendMessage("Next", sessionID: primary, overrideModel: model)
            let query = try XCTUnwrap(oracle.activeQueryId(for: primary))
            await edit.submit(to: oracle, policy: .standard)
            XCTAssertEqual(oracle.activeQueryId(for: primary), query)
            XCTAssertEqual(oracle.messagesSnapshot(for: primary).first?.id, question.id)
            await oracle.cancelAllActiveSessionStreams(skipPartialParseAndSave: true)
            await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
        }

        func testStopLeavesTheSiblingAndTheNextQueryAnswering() async throws {
            for (isGroup, hasOwner) in [(true, true), (false, true), (false, false)] {
                let fixture = try await makeFixture()
                defer { fixture.cleanup() }
                let oracle = fixture.oracleViewModel
                // The pill belongs to a later run of the agent that asked.
                let (pill, group) = installGroup(in: fixture)
                for index in oracle.sessions.indices {
                    if !isGroup {
                        oracle.sessions[index].oracleGroup = nil
                    }
                    if !hasOwner {
                        oracle.sessions[index].agentModeSessionID = nil
                        oracle.sessions[index].agentModeRunID = nil
                    }
                }
                let primary = oracle.sessions[0]
                let selected = oracle.sessions[1]
                let otherAgent = AgentOraclePill(
                    oracleViewModel: oracle, windowID: 1, currentTabID: fixture.tabID,
                    activeAgentSessionID: UUID(), activeRunID: selected.agentModeRunID
                )
                let choice = AgentOraclePill.PopoverPresentation(anchor: selected, isExplicit: false, route: .standard)
                oracle.currentSessionID = primary.id
                let models = group.members.map { AIModel.openaiCustom(name: $0.modelRaw) }
                let streams = installStreams(in: fixture, models: models)
                defer { streams.forEach { $0.finish() } }

                let continued = XCTestExpectation(description: "The primary received another word after Stop")
                await oracle.sendMessage("Question", sessionID: primary.id, overrideModel: models[0]) { _, _ in continued.fulfill() }
                await oracle.sendMessage("Question", sessionID: selected.id, overrideModel: models[1])
                XCTAssertEqual(oracle.streamingSessions, [primary.id, selected.id])
                XCTAssertEqual(otherAgent.stopAction(for: choice) == nil, hasOwner)
                XCTAssertNil(pill.stopAction(for: .init(anchor: selected, isExplicit: true, route: .generatedAnswerReadOnly)))
                let stop = try XCTUnwrap(pill.stopAction(for: choice), "group: \(isGroup), owner: \(hasOwner)")
                await stop()
                XCTAssertNil(pill.stopAction(for: choice))
                XCTAssertEqual(oracle.streamingSessions, [primary.id])
                streams[0].yield(ChatStreamOutput(text: "Still answering", reasoning: nil, tokens: ChatTokenInfo()))
                await fulfillment(of: [continued], timeout: 5)
                XCTAssertEqual(oracle.messagesSnapshot(for: primary.id).last?.content, "Still answering")

                await oracle.sendMessage("Next", sessionID: selected.id, overrideModel: models[2])
                let replacement = try XCTUnwrap(oracle.activeQueryId(for: selected.id))
                await stop()
                XCTAssertEqual(oracle.activeQueryId(for: selected.id), replacement)
                await oracle.cancelAllActiveSessionStreams(skipPartialParseAndSave: true)
            }
        }

        func testAClientsRunningAnswerIsInTheAgentsMenuUntilItStops() async throws {
            for isGroup in [false, true] {
                let fixture = try await makeFixture()
                defer { fixture.cleanup() }
                let oracle = fixture.oracleViewModel
                let (pill, group) = installGroup(in: fixture)
                // An MCP client's chats have no owner.
                for index in oracle.sessions.indices {
                    oracle.sessions[index].agentModeSessionID = nil
                    oracle.sessions[index].agentModeRunID = nil
                    if !isGroup {
                        oracle.sessions[index].oracleGroup = nil
                    }
                }
                let running = oracle.sessions[1]
                let entry = oracle.sessions[isGroup ? 0 : 1].id
                let own = ChatSession(
                    workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, agentModeSessionID: pill.activeAgentSessionID,
                    agentModeRunID: pill.activeRunID, messages: running.messages
                )
                let otherTab = ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.otherTabID, messages: [])
                oracle.sessions += [own, otherTab]
                XCTAssertEqual(pill.menuSessions(showing: own).map(\.id), [own.id])

                let models = ["Client", "Other tab"].map { AIModel.openaiCustom(name: $0) }
                let streams = installStreams(in: fixture, models: models)
                defer { streams.forEach { $0.finish() } }
                await oracle.sendMessage("Question", sessionID: running.id, overrideModel: models[0])
                await oracle.sendMessage("Question", sessionID: otherTab.id, overrideModel: models[1])
                XCTAssertEqual(oracle.streamingSessions, [running.id, otherTab.id])
                XCTAssertEqual(Set(pill.menuSessions(showing: own).map(\.id)), [own.id, entry], "group: \(isGroup)")
                XCTAssertEqual(pill.laneButtons(for: entry).lanes.map(\.id), isGroup ? group.members.map(\.chatID) : [])

                let choice = AgentOraclePill.PopoverPresentation(anchor: running, isExplicit: false, route: .standard)
                let stop = try XCTUnwrap(pill.stopAction(for: choice))
                await stop()
                XCTAssertEqual(oracle.streamingSessions, [otherTab.id])
                XCTAssertEqual(pill.menuSessions(showing: own).map(\.id), [own.id], "group: \(isGroup)")
                XCTAssertEqual(pill.presentedSession(for: choice)?.id, running.id, "The popover keeps the chat, group: \(isGroup)")
                XCTAssertEqual(oracle.sessions.first { $0.id == own.id }?.messages, own.messages)
                await oracle.cancelAllActiveSessionStreams(skipPartialParseAndSave: true)
                await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
            }
        }

        func testEachCopyOfAnAnswerKeepsItsReasoning() async throws {
            // An agent's fork opens in the popover, and any other fork becomes the active chat.
            for (isOwned, originalStays) in [(false, false), (false, true), (true, true)] {
                let fixture = try await makeFixture()
                defer { fixture.cleanup() }
                let oracle = fixture.oracleViewModel
                let chat = ChatSession(
                    workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, agentModeSessionID: isOwned ? UUID() : nil, messages: []
                )
                let elsewhere = (0 ..< 2).map { _ in
                    ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, messages: [StoredMessage(isUser: true, rawText: "?")])
                }
                oracle.sessions = [chat] + elsewhere
                await oracle.switchToSession(chat.id)
                let model = AIModel.openaiCustom(name: "Thinking")
                let stream = installStreams(in: fixture, models: [model])[0]
                defer { stream.finish() }
                let answered = expectation(description: "The answer is complete")
                let observation = oracle.$streamingSessions.dropFirst().first(where: \.isEmpty).sink { _ in answered.fulfill() }
                defer { observation.cancel() }
                await oracle.sendMessage("Question", sessionID: chat.id, overrideModel: model)
                stream.yield(ChatStreamOutput(text: "Answer", reasoning: "Because", tokens: ChatTokenInfo()))
                stream.yield(ChatStreamOutput(text: "", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                stream.finish()
                await fulfillment(of: [answered], timeout: 5)
                await oracle.drainTrackedAutosaves(for: fixture.workspace.id)

                let answer = try XCTUnwrap(oracle.messagesSnapshot(for: chat.id).last)
                func reasoning(in chatID: UUID) -> String {
                    oracle.bindingForReasoningContent(of: answer.id, in: chatID).wrappedValue
                }
                let forked = await oracle.forkChatSession(from: answer.id, in: chat.id)
                let fork = try XCTUnwrap(forked)
                await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
                let label = "owned: \(isOwned), original stays: \(originalStays)"
                XCTAssertEqual([chat.id, fork].map(reasoning), ["Because", "Because"], label)

                let (kept, unloaded) = originalStays ? (chat.id, fork) : (fork, chat.id)
                oracle.pinSession(kept)
                // As when an agent continues the chat, which reads its file again.
                let url = try XCTUnwrap(oracle.sessions.first { $0.id == kept }?.fileURL)
                try await oracle.refreshOracleChat(oracle.chatData.loadChatSession(from: url))
                XCTAssertEqual(reasoning(in: kept), "Because", label)
                for other in elsewhere {
                    await oracle.switchToSession(other.id)
                    await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
                }
                XCTAssertTrue(oracle.messagesSnapshot(for: unloaded).isEmpty, label)
                XCTAssertEqual([kept, unloaded].map(reasoning), ["Because", ""], label)
                await oracle.removeMessage(answer.id, from: kept)
                XCTAssertEqual(reasoning(in: kept), "", label)
                await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
            }
        }

        /// Detached token estimates can publish while the test is waiting for a word.
        @TaskLocal private static var inStream = false

        func testStreamDeltasNotifyOnlyTheAddressedTranscript() async throws {
            let fixture = try await makeFixture()
            defer { fixture.cleanup() }
            let oracle = fixture.oracleViewModel
            let chats = (0 ..< 3).map {
                ChatSession(
                    workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Chat \($0)",
                    savedAt: Date(timeIntervalSince1970: Double($0)), messages: []
                )
            }
            oracle.sessions = chats
            // The tab change that the fixture queued can arrive at any time. It shows the tab's own chat.
            oracle.workspaceManager.setActiveChatSessionID(chats[0].id, forTabID: fixture.tabID)
            await oracle.ensureActiveSessionForCurrentTab()
            let models = chats.map { AIModel.openaiCustom(name: $0.name) }
            let streams = installStreams(in: fixture, models: models)
            defer { streams.forEach { $0.finish() } }

            var progress: XCTestExpectation?
            await Self.$inStream.withValue(true) {
                for i in chats.indices {
                    await oracle.sendMessage("Question", sessionID: chats[i].id, overrideModel: models[i]) { _, _ in
                        XCTAssertTrue(Self.inStream)
                        progress?.fulfill()
                    }
                }
            }

            func deliver(_ i: Int, text: String, reasoning: String? = nil) async {
                let delivered = expectation(description: "Chat \(i) applied the delta")
                progress = delivered
                streams[i].yield(ChatStreamOutput(text: text, reasoning: reasoning, tokens: ChatTokenInfo()))
                await fulfillment(of: [delivered], timeout: 5)
                XCTAssertEqual(oracle.currentSessionID, chats[0].id)
                XCTAssertEqual(oracle.messages.last, oracle.messagesSnapshot(for: chats[0].id).last)
            }
            for i in chats.indices {
                await deliver(i, text: "Start")
            }
            XCTAssertEqual(oracle.streamingSessions, Set(chats.map(\.id)))
            let shown = await oracle.ensureActiveSessionForCurrentTab()
            XCTAssertEqual(shown, chats[0].id)

            var subscriptions = Set<AnyCancellable>()
            var global = 0
            var counts = [0, 0, 0]
            oracle.objectWillChange.sink {
                if Self.inStream {
                    global += 1
                }
            }.store(in: &subscriptions)
            for i in chats.indices {
                oracle.transcriptChanges(for: chats[i].id).sink { _ in counts[i] += 1 }.store(in: &subscriptions)
            }

            for i in [0, 1] {
                for reasoning in [false, true] {
                    counts = [0, 0, 0]
                    global = 0
                    await deliver(i, text: reasoning ? "" : " word", reasoning: reasoning ? "thought" : nil)
                    XCTAssertEqual(global, 0)
                    XCTAssertEqual(counts, i == 0 ? [1, 0, 0] : [0, 1, 0])
                    let message = try XCTUnwrap(oracle.messagesSnapshot(for: chats[i].id).last)
                    XCTAssertEqual(message.content, "Start word")
                    XCTAssertFalse(message.isFinalized)
                    if reasoning {
                        XCTAssertEqual(oracle.bindingForReasoningContent(of: message.id, in: chats[i].id).wrappedValue, "thought")
                    }
                }
            }
            await oracle.cancelAllActiveSessionStreams(skipPartialParseAndSave: true)
        }
    #endif

    private static var nextFixtureWindowID = -1200

    private static func allocateFixtureWindowID() -> Int {
        nextFixtureWindowID -= 1
        return nextFixtureWindowID
    }

    private func makeFixture() async throws -> Fixture {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let composition = WindowStateCompositionFactory.make(
            windowID: Self.allocateFixtureWindowID(),
            deferredInitialAgentSystemWorkspaceRefresh: true,
            sharedMCPService: MCPService()
        )
        await composition.workspaceManager.awaitInitialized()

        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentOraclePillRoutingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)

        var workspace = try XCTUnwrap(composition.workspaceManager.activeWorkspace)
        let tabID = UUID()
        let otherTabID = UUID()
        workspace.customStoragePath = storageRoot
        workspace.composeTabs = [ComposeTabState(id: tabID), ComposeTabState(id: otherTabID)]
        workspace.activeComposeTabID = tabID
        if let index = composition.workspaceManager.workspaces.firstIndex(where: { $0.id == workspace.id }) {
            composition.workspaceManager.workspaces[index] = workspace
        }
        composition.workspaceManager.activeWorkspace = workspace
        composition.promptManager.loadComposeTabsFromWorkspace(workspace)
        await composition.oracleViewModel.loadSessionsFromWorkspace()
        composition.oracleViewModel.sessions = []

        return Fixture(
            composition: composition,
            workspace: workspace,
            tabID: tabID,
            otherTabID: otherTabID,
            storageRoot: storageRoot
        )
    }

    @MainActor
    private struct Fixture {
        let composition: WindowStateComposition
        let workspace: WorkspaceModel
        let tabID: UUID
        let otherTabID: UUID
        let storageRoot: URL

        var oracleViewModel: OracleViewModel {
            composition.oracleViewModel
        }

        func cleanup() {
            oracleViewModel.sessions = []
            try? FileManager.default.removeItem(at: storageRoot)
        }
    }
}
