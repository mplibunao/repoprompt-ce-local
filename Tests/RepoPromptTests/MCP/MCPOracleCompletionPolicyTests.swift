import Combine
import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    @MainActor
    final class MCPOracleCompletionPolicyTests: XCTestCase {
        func testOracleEndpointsSelectExplicitCompletionPolicies() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "endpoint-policy")
            addTeardownBlock { await fixture.cleanup() }

            let manager = fixture.window.workspaceManager
            let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            manager.workspaces[index].repoPaths = []

            var observedPolicies: [OracleResponseCompletionPolicy] = []
            fixture.window.mcpServer.setOracleChatSendOverrideForTesting { _, _, _, completionPolicy in
                observedPolicies.append(completionPolicy)
                return [
                    "chat_id": .string("policy-test"),
                    "response": .string("ok")
                ]
            }
            defer {
                fixture.window.mcpServer.setOracleChatSendOverrideForTesting(nil)
            }

            try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
                let single = try await fixture.window.mcpServer.executeOracleSendForTesting(args: [
                    "message": .string("strict"),
                    "mode": .string("chat"),
                    "new_chat": .bool(true)
                ])
                XCTAssertEqual(single.objectValue?["response"]?.stringValue, "ok")
                XCTAssertNil(single.objectValue?["oracle_export_path"])
                _ = try await fixture.window.mcpServer.executeAskOracleForTesting(args: [
                    "message": .string("ask"),
                    "mode": .string("chat"),
                    "new_chat": .bool(true)
                ])
            }

            XCTAssertEqual(observedPolicies, [.contextBuilderStrict, .contextBuilderStrict])
        }

        func testOracleSendAdapterForwardsStrictPolicyWithoutInteractiveWatchdog() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "adapter-policy")
            addTeardownBlock { await fixture.cleanup() }
            let strictActivity = expectation(description: "strict content observed")

            let execution = Task { @MainActor in
                try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
                    try await fixture.window.mcpServer.executeOracleSendForTesting(args: [
                        "message": .string("strict adapter"),
                        "mode": .string("chat"),
                        "new_chat": .bool(true)
                    ])
                }
            }

            await fixture.stream.waitUntilReady()
            let sessionID = try XCTUnwrap(fixture.window.oracleViewModel.currentSessionID)
            let queryID = try XCTUnwrap(fixture.window.oracleViewModel.activeQueryId(for: sessionID))
            let observerID = fixture.window.oracleViewModel.addMessageLifecycleActivityObserver(for: queryID) { event in
                if event.kind == .streamActivity {
                    strictActivity.fulfill()
                }
            }
            defer {
                fixture.window.oracleViewModel.removeMessageLifecycleActivityObserver(
                    for: queryID,
                    observerID: observerID
                )
            }

            await fixture.stream.yield(ChatStreamOutput(
                text: "adapter answer",
                reasoning: nil,
                tokens: ChatTokenInfo()
            ))
            await fulfillment(of: [strictActivity], timeout: 1)
            XCTAssertFalse(fixture.window.oracleViewModel.hasStreamInactivityWatchdogForTesting(for: queryID))

            await fixture.stream.yield(ChatStreamOutput(
                text: "",
                reasoning: nil,
                tokens: ChatTokenInfo(),
                terminalOutcome: .completed
            ))
            await fixture.stream.finish()
            let result = try await execution.value
            guard case let .object(reply) = result else {
                return XCTFail("Expected object reply")
            }
            XCTAssertEqual(reply["response"]?.stringValue, "adapter answer")

            let interactiveActivity = expectation(description: "interactive content observed")
            let startedInteractiveQueryID = await fixture.window.oracleViewModel.sendMessage(
                "interactive control",
                sessionID: sessionID,
                overrideModel: fixture.model,
                overrideMode: .chat,
                selectionOverride: StoredSelection(),
                overrideAIMessage: AIMessage(systemPrompt: "system", userMessage: "interactive control"),
                completionPolicy: .interactive
            )
            let interactiveQueryID = try XCTUnwrap(startedInteractiveQueryID)
            let interactiveObserverID = fixture.window.oracleViewModel.addMessageLifecycleActivityObserver(
                for: interactiveQueryID
            ) { event in
                if event.kind == .streamActivity {
                    interactiveActivity.fulfill()
                }
            }
            defer {
                fixture.window.oracleViewModel.removeMessageLifecycleActivityObserver(
                    for: interactiveQueryID,
                    observerID: interactiveObserverID
                )
            }
            await fixture.stream.waitUntilReady()
            await fixture.stream.yield(ChatStreamOutput(
                text: "interactive answer",
                reasoning: nil,
                tokens: ChatTokenInfo()
            ))
            await fulfillment(of: [interactiveActivity], timeout: 1)
            XCTAssertTrue(
                fixture.window.oracleViewModel.hasStreamInactivityWatchdogForTesting(for: interactiveQueryID),
                "The control proves the DEBUG observation detects the interactive watchdog"
            )
            await fixture.stream.yield(ChatStreamOutput(
                text: "",
                reasoning: nil,
                tokens: ChatTokenInfo(),
                terminalOutcome: .completed
            ))
            await fixture.stream.finish()
            let interactiveResponse = try await fixture.window.oracleViewModel
                .waitForContextBuilderCompletion(interactiveQueryID)
            XCTAssertEqual(interactiveResponse, "interactive answer")
        }

        func testPreRegistrationCancellationSettlesBeforeProviderCompletion() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "strict-cancellation-race")
            addTeardownBlock { await fixture.cleanup() }
            let startedQueryID = await fixture.window.oracleViewModel.sendMessage(
                "pending strict wait",
                sessionID: fixture.sessionID,
                overrideModel: fixture.model,
                overrideMode: .chat,
                selectionOverride: StoredSelection(),
                overrideAIMessage: AIMessage(systemPrompt: "system", userMessage: "pending strict wait"),
                completionPolicy: .contextBuilderStrict
            )
            let queryID = try XCTUnwrap(startedQueryID)
            await fixture.stream.waitUntilReady()
            XCTAssertEqual(fixture.window.oracleViewModel.activeQueryId(for: fixture.sessionID), queryID)

            let cancelled = expectation(description: "pre-registration strict waiter cancelled")
            let waiter = Task {
                do {
                    _ = try await fixture.window.oracleViewModel.waitForContextBuilderCompletion(queryID)
                    XCTFail("Expected cancellation")
                } catch is CancellationError {
                    cancelled.fulfill()
                } catch {
                    XCTFail("Unexpected error: \(error)")
                }
            }
            waiter.cancel()
            await fulfillment(of: [cancelled], timeout: 1)
            XCTAssertEqual(fixture.window.oracleViewModel.activeQueryId(for: fixture.sessionID), queryID)

            await fixture.stream.finish()
            await fixture.window.oracleViewModel.cancelAIResponse(
                in: fixture.sessionID,
                skipPartialParseAndSave: true
            )
        }

        func testRegisteredStrictWaiterCancellationSettlesBeforeProviderCompletion() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "registered-strict-cancellation")
            addTeardownBlock { await fixture.cleanup() }
            let startedQueryID = await fixture.window.oracleViewModel.sendMessage(
                "registered strict wait",
                sessionID: fixture.sessionID,
                overrideModel: fixture.model,
                overrideMode: .chat,
                selectionOverride: StoredSelection(),
                overrideAIMessage: AIMessage(systemPrompt: "system", userMessage: "registered strict wait"),
                completionPolicy: .contextBuilderStrict
            )
            let queryID = try XCTUnwrap(startedQueryID)
            await fixture.stream.waitUntilReady()
            XCTAssertEqual(fixture.window.oracleViewModel.activeQueryId(for: fixture.sessionID), queryID)

            let cancelled = expectation(description: "registered strict waiter cancelled")
            let waiter = Task {
                do {
                    _ = try await fixture.window.oracleViewModel.waitForContextBuilderCompletion(queryID)
                    XCTFail("Expected cancellation")
                } catch is CancellationError {
                    cancelled.fulfill()
                } catch {
                    XCTFail("Unexpected error: \(error)")
                }
            }
            let registrationObserved = expectation(description: "strict waiter registered in finalisation hub")
            let registrationProbe = Task {
                while !Task.isCancelled {
                    if await fixture.window.oracleViewModel.hasFinalisationWaiterForTesting(for: queryID) {
                        registrationObserved.fulfill()
                        return
                    }
                    await Task.yield()
                }
            }
            await fulfillment(of: [registrationObserved], timeout: 1)
            registrationProbe.cancel()
            let waiterWasRegistered = await fixture.window.oracleViewModel
                .hasFinalisationWaiterForTesting(for: queryID)
            XCTAssertTrue(
                waiterWasRegistered,
                "Cancellation must exercise a waiter already registered in the finalisation hub"
            )

            waiter.cancel()
            await fulfillment(of: [cancelled], timeout: 1)
            let waiterRemainsRegistered = await fixture.window.oracleViewModel
                .hasFinalisationWaiterForTesting(for: queryID)
            XCTAssertFalse(waiterRemainsRegistered)
            XCTAssertEqual(fixture.window.oracleViewModel.activeQueryId(for: fixture.sessionID), queryID)

            await fixture.stream.finish()
            await fixture.window.oracleViewModel.cancelAIResponse(
                in: fixture.sessionID,
                skipPartialParseAndSave: true
            )
        }

        func testPreparedOverridePreservesDeletionPatchAtTransport() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "prepared-deletion-patch")
            addTeardownBlock { await fixture.cleanup() }
            let rawPrompt = "Review the removal of obsolete settings."
            let deletionPatch = """
            diff --git a/obsolete.txt b/obsolete.txt
            deleted file mode 100644
            --- a/obsolete.txt
            +++ /dev/null
            @@ -1,3 +0,0 @@
            -ORACLE_DELETION_ALPHA
            -ORACLE_DELETION_BETA
            -ORACLE_DELETION_GAMMA

            """
            let preparedMessage = PromptPackagingService.buildAIMessage(
                systemPrompt: "Prepared review system sentinel.",
                metaInstructions: [],
                fileTree: "",
                fileContents: [],
                gitDiff: deletionPatch,
                conversation: [ConversationEntry(role: .user, content: rawPrompt)],
                temperature: nil,
                promptSectionsOrder: PromptSection.allCases,
                disabledPromptSections: []
            )
            let submissions = TransportSubmissions()
            let stream = fixture.stream
            fixture.window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { message, _ in
                submissions.messages.append(message)
                return await stream.makeStream()
            }

            let startedQueryID = await fixture.window.oracleViewModel.sendMessage(
                rawPrompt,
                sessionID: fixture.sessionID,
                overrideModel: fixture.model,
                overrideMode: .review,
                selectionOverride: StoredSelection(),
                overrideAIMessage: preparedMessage,
                completionPolicy: .contextBuilderStrict
            )
            let queryID = try XCTUnwrap(startedQueryID)
            await fixture.stream.waitUntilReady()
            await fixture.stream.yield(ChatStreamOutput(
                text: "Prepared payload received.",
                reasoning: nil,
                tokens: ChatTokenInfo()
            ))
            await fixture.stream.yield(ChatStreamOutput(
                text: "",
                reasoning: nil,
                tokens: ChatTokenInfo(),
                terminalOutcome: .completed
            ))
            await fixture.stream.finish()
            let response = try await fixture.window.oracleViewModel.waitForContextBuilderCompletion(queryID)
            XCTAssertEqual(response, "Prepared payload received.")

            XCTAssertEqual(submissions.messages.count, 1)
            let submitted = try XCTUnwrap(submissions.messages.first)
            XCTAssertEqual(submitted.gitDiff, deletionPatch)
            XCTAssertEqual(submitted.systemPrompt, "Prepared review system sentinel.")
            XCTAssertEqual(
                submitted.conversationMessages.last(where: { $0.role == .user })?.content,
                "<user_instructions>\nReview the removal of obsolete settings.\n</user_instructions>"
            )
        }

        func testStrictRejectedOverrideFailsWithoutTransportSubmission() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "strict-override-rejection")
            addTeardownBlock { await fixture.cleanup() }
            let mismatchedMessage = PromptPackagingService.buildAIMessage(
                systemPrompt: "Prepared review system sentinel.",
                metaInstructions: [],
                fileTree: "",
                fileContents: [],
                gitDiff: nil,
                conversation: [ConversationEntry(role: .user, content: "Different request.")],
                temperature: nil,
                promptSectionsOrder: PromptSection.allCases,
                disabledPromptSections: []
            )
            let submissions = TransportSubmissions()
            fixture.window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { message, _ in
                submissions.messages.append(message)
                throw UnexpectedTransportSubmission()
            }

            let startedQueryID = await fixture.window.oracleViewModel.sendMessage(
                "Review the prepared request.",
                sessionID: fixture.sessionID,
                overrideModel: fixture.model,
                overrideMode: .review,
                selectionOverride: StoredSelection(),
                overrideAIMessage: mismatchedMessage,
                completionPolicy: .contextBuilderStrict
            )
            let queryID = try XCTUnwrap(startedQueryID)
            let rejection = "Context Builder prepared message was rejected: "
                + "The prepared message's last user entry is missing or does not match the current send input. "
                + "No request was sent to the provider."

            XCTAssertEqual(
                fixture.window.oracleViewModel.finalizedAssistantContent(for: queryID, in: fixture.sessionID),
                "Error: \(rejection)"
            )
            do {
                _ = try await fixture.window.oracleViewModel.waitForContextBuilderCompletion(queryID)
                XCTFail("Expected the rejected override to fail the query")
            } catch let error as OracleContextBuilderCompletionError {
                XCTAssertEqual(error, .providerStreamFailed(message: rejection))
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(submissions.messages.count, 0)
            XCTAssertNil(fixture.window.oracleViewModel.activeQueryId(for: fixture.sessionID))
        }

        func testUnavailableModelKeepsItsErrorAfterTheQuestionOnReload() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "unavailable-model")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let turns = makeTurnDriver(for: fixture)
            let first = try await turns.start("First", in: fixture.sessionID)
            try await finish(first, in: fixture, turns: turns)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)

            fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
            markControls(of: first, in: fixture)
            let failed = await oracle.sendMessage("Second", sessionID: fixture.sessionID, overrideModel: .gpt5)
            XCTAssertNil(oracle.mcpModelInfo)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let file = try XCTUnwrap(oracle.sessions.first { $0.id == fixture.sessionID }?.fileURL)
            await oracle.loadChatSession(from: file)
            let messages = oracle.messagesSnapshot(for: fixture.sessionID)
            XCTAssertEqual(messages.dropLast().map(\.content), ["First", Self.replacementChunks.joined(), "Second"])
            XCTAssertEqual(messages.last?.id, failed)
            XCTAssertTrue(messages.last?.content.contains("not available") == true)

            fixture.window.apiSettingsViewModel.isOpenAIKeyValid = true
            let next = try await turns.start("Third", in: fixture.sessionID)
            try await finish(next, in: fixture, turns: turns)
        }

        func testAutosaveDoesNotMarkALaterEditAsSaved() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "later-edit")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let answer = StoredMessage(isUser: false, rawText: "First", sequenceIndex: 0)
            let chat = ChatSession(workspaceID: fixture.workspaceID, messages: [answer])
            oracle.refreshOracleChat(chat)
            oracle.currentSessionID = chat.id
            oracle.autosaveChatHistory(for: chat.id, force: true)
            oracle.updateMessage(withId: answer.id) { $0.updateContent("Edited") }
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let file = try XCTUnwrap(oracle.sessions.first { $0.id == chat.id }?.fileURL)
            let first = try await oracle.chatData.loadChatSession(from: file)
            XCTAssertEqual(first.messages.last?.rawText, "First")

            oracle.autosaveChatHistory()
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let second = try await oracle.chatData.loadChatSession(from: file)
            XCTAssertEqual(second.messages.last?.rawText, "Edited")
        }

        func testRestoreFindsTheBindingChosenAfterListing() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "restore-bound")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let manager = fixture.window.workspaceManager
            let workspace = try XCTUnwrap(manager.activeWorkspace)
            var earlier = workspace
            earlier.name = "Earlier"
            let answer = StoredMessage(isUser: false, rawText: "Earlier answer", sequenceIndex: 0)
            let chat = ChatSession(workspaceID: workspace.id, composeTabID: fixture.tabID, messages: [answer])
            let file = try await oracle.chatData.saveChatSession(chat, for: earlier)
            try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: file.path)
            for _ in 0 ..< 50 {
                let distractor = StoredMessage(isUser: false, rawText: "Newer answer", sequenceIndex: 0)
                let newer = ChatSession(workspaceID: workspace.id, composeTabID: fixture.tabID, messages: [distractor])
                _ = try await oracle.chatData.saveChatSession(newer, for: earlier)
            }
            await oracle.loadSessionsFromWorkspace()
            XCTAssertEqual(oracle.messages.map(\.content), ["Newer answer"])
            XCTAssertNil(oracle.resolveSession(id: chat.shortID))
            manager.setActiveChatSessionID(chat.id, forTabID: fixture.tabID)

            let restored = await oracle.ensureActiveSessionForCurrentTab()
            XCTAssertEqual(restored, chat.id)
            XCTAssertEqual(oracle.messages.map(\.content), ["Earlier answer"])
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), chat.id)
        }

        func testTabSwitchDiscardsRestoreButAllowsBackgroundLookup() async throws {
            guard #available(macOS 26, *) else { throw XCTSkip("Starting the read synchronously requires Task.immediate") }
            for background in [false, true] {
                let route = background ? "background" : "restore"
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: route)
                addTeardownBlock { await fixture.cleanup() }
                let oracle = fixture.window.oracleViewModel
                let manager = fixture.window.workspaceManager
                let prompts = fixture.window.promptManager
                let other = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Other")
                var workspace = try XCTUnwrap(manager.activeWorkspace)
                workspace.activeComposeTabID = try XCTUnwrap(other).id
                let chat = try await fixture.savedAnswer()
                manager.setActiveChatSessionID(background ? fixture.sessionID : chat.id, forTabID: fixture.tabID)

                let lookup = Task.immediate { @MainActor () throws -> UUID? in
                    if background {
                        return try await oracle.locateOrCreateChat(chat.id.uuidString, tabID: fixture.tabID, activateInUI: false)
                    }
                    return await oracle.ensureActiveSessionForCurrentTab()
                }
                prompts.loadComposeTabsFromWorkspace(workspace)
                let opened = try await lookup.value
                XCTAssertEqual(opened, background ? chat.id : nil, route)
                XCTAssertEqual(oracle.resolveSession(id: chat.shortID)?.id, opened, route)
                XCTAssertEqual(prompts.activeComposeTabID, other?.id, route)
                XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), chat.id, route)
            }
        }

        func testExplicitSendRefusesAnOwnerChangeDuringLookup() async throws {
            guard #available(macOS 26, *) else { throw XCTSkip("Starting the read synchronously requires Task.immediate") }
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "changed-owner")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let manager = fixture.window.workspaceManager
            var chat = try await fixture.savedAnswer()
            let binding = manager.activeChatSessionID(forTabID: fixture.tabID)
            let turns = makeTurnDriver(for: fixture)
            oracle.setOracleTurnObserverForTesting(nil)

            let send = Task.immediate { @MainActor [chat] in
                try await oracle.tool_chatSend(
                    args: ["chat_id": .string(chat.id.uuidString), "message": .string("Continue")],
                    promptVM: fixture.window.promptManager, completionPolicy: .contextBuilderStrict,
                    selected: .init(model: fixture.model, mcpControlInfo: nil, chatPresetID: nil)
                )
            }
            chat.agentModeSessionID = UUID()
            oracle.sessions.append(chat)
            let result = await send.result
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is ChatToolError) }
            XCTAssertEqual(oracle.resolveSession(id: chat.shortID), chat)
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), binding)
            XCTAssertEqual(oracle.currentSessionID, fixture.sessionID)
            XCTAssertTrue(turns.submissions.messages.isEmpty)
        }

        func testConcurrentRegistrationCannotReplaceANewerBinding() async throws {
            guard #available(macOS 26, *) else { throw XCTSkip("Starting the read synchronously requires Task.immediate") }
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "changed-binding")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let manager = fixture.window.workspaceManager
            for listed in [false, true] {
                let chat = try await fixture.savedAnswer()
                if listed {
                    oracle.sessions.append(chat.listStub())
                }
                let lookup = Task.immediate { @MainActor in
                    try await oracle.locateOrCreateChat(chat.id.uuidString, tabID: fixture.tabID, activateInUI: false)
                }
                if !listed {
                    oracle.refreshOracleChat(chat)
                }
                let newer = UUID()
                manager.setActiveChatSessionID(newer, forTabID: fixture.tabID)
                let result = await lookup.result
                XCTAssertThrowsError(try result.get())
                XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), newer)
            }
        }

        func testGeneratedAnswerKeepsTheLatestSelection() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "generated-answer")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let manager = fixture.window.workspaceManager
            let chat = try await fixture.savedAnswer("Generated answer")
            let original = manager.activeChatSessionID(forTabID: fixture.tabID)

            for rebind in [true, false] {
                manager.setActiveChatSessionID(original, forTabID: fixture.tabID)
                let listed = try await fixture.savedAnswer("Listed answer")
                oracle.sessions.append(listed.listStub())
                let newer = UUID()
                let next = oracle.transcriptChanges(for: listed.id).first().sink { _ in
                    if rebind {
                        manager.setActiveChatSessionID(newer, forTabID: fixture.tabID)
                    } else {
                        oracle.selectSession(byShortID: chat.shortID)
                    }
                }
                defer { next.cancel() }
                oracle.selectSession(byShortID: listed.shortID)
                let loaded = await MCPWindowTestSupport.waitUntil(timeout: .seconds(3)) {
                    rebind ? !oracle.messagesSnapshot(for: listed.id).isEmpty : oracle.currentSessionID == chat.id
                }
                XCTAssertTrue(loaded)
                XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), rebind ? newer : chat.id)
                XCTAssertEqual(oracle.currentSessionID, rebind ? fixture.sessionID : chat.id)
            }
            XCTAssertEqual(oracle.messages.map(\.content), ["Generated answer"])

            let older = try await fixture.savedAnswer()
            oracle.selectSession(byShortID: older.shortID)
            oracle.selectSession(byShortID: chat.shortID)
            let loaded = await MCPWindowTestSupport.waitUntil(timeout: .seconds(3)) { oracle.resolveSession(id: older.shortID) != nil }
            XCTAssertTrue(loaded)
            XCTAssertEqual(oracle.currentSessionID, chat.id)
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), chat.id)
        }

        func testOracleSendContinuesTheBoundChatAfterSwitchingWorkspaces() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "bound-workspace")
            addTeardownBlock { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let oracle = fixture.window.oracleViewModel
            let chat = try await fixture.savedAnswer()
            let original = try XCTUnwrap(chat.fileURL)

            let other = manager.createWorkspace(name: "Other", repoPaths: [], ephemeral: true)
            await manager.switchWorkspace(to: other, saveState: false, reason: "background follow-up")
            await oracle.loadSessionsFromWorkspace()
            let displayed = try XCTUnwrap(oracle.currentSessionID)
            XCTAssertEqual(manager.activeWorkspaceID, other.id)
            let tabID = try XCTUnwrap(prompt.activeComposeTabID)
            XCTAssertNotEqual(tabID, fixture.tabID)
            prompt.promptText = "Draft in the other workspace"
            XCTAssertFalse(oracle.sessions.contains { $0.id == chat.id })

            XCTAssertEqual(fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID]?.tabID, fixture.tabID)
            let turns = makeTurnDriver(for: fixture)
            fixture.answerWith("Later")
            let reply = try await turns.outcome(of: turns.call([
                "chat_id": .string(chat.shortID), "message": .string("Continue"), "mode": .string("chat")
            ])).get()
            XCTAssertEqual(reply.objectValue?["chat_id"]?.stringValue, chat.shortID)
            XCTAssertEqual(reply.objectValue?["response"]?.stringValue, "Later")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let saved = try await oracle.chatData.loadChatSession(from: original)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Earlier", "Continue", "Later"])
            XCTAssertEqual(manager.activeWorkspaceID, other.id)
            XCTAssertEqual(prompt.activeComposeTabID, tabID)
            XCTAssertEqual(prompt.promptText, "Draft in the other workspace")
            XCTAssertEqual(oracle.currentSessionID, displayed)
        }

        /// A workspace switch leaves every pin to its holder. An earlier call that ends after the switch
        /// releases only its own, so the next call on the same chat can still read its answer.
        func testPinsFromBeforeAWorkspaceSwitchLeaveTheNextAnswerReadable() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "pins-across-workspaces")
            addTeardownBlock { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let prompts = fixture.window.promptManager
            let oracle = fixture.window.oracleViewModel
            let home = try XCTUnwrap(manager.activeWorkspace)
            let chat = try await fixture.savedAnswer()
            let opened = try await fixture.savedAnswer()
            oracle.sessions += [chat, opened.listStub()]
            let turns = makeTurnDriver(for: fixture)
            let earlier = try await turns.start("Earlier question", in: chat.id)

            // The window leaves while it is still opening another chat, which is pinned meanwhile.
            let opening = Task { await oracle.switchToSession(opened.id) }
            for _ in 0 ..< 1000 where oracle.sessionSwitchInProgressID != opened.id {
                await Task.yield()
            }
            XCTAssertEqual(oracle.sessionSwitchInProgressID, opened.id)
            await oracle.loadSessionsFromWorkspace()
            await opening.value
            XCTAssertFalse(oracle.isSessionPinnedForTesting(opened.id))
            let other = manager.createWorkspace(name: "Other", repoPaths: [], ephemeral: true)
            for workspace in [other, home] {
                await manager.switchWorkspace(to: workspace, saveState: false, reason: "pins")
                await oracle.loadSessionsFromWorkspace()
            }

            // The current chat and the two shown last can't be unloaded, so show others in another tab.
            let background = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Background")
            try await prompts.switchComposeTab(XCTUnwrap(background).id)
            for name in ["Shown 1", "Shown 2", "Shown 3"] {
                await oracle.startNewChatSession(name: name, reuseBlankSession: false)
            }

            let later = try await turns.start("Later question", in: chat.id)
            turns.release(earlier.queryID)
            _ = try await turns.outcome(of: earlier.call)
            // Another chat's call ends once the answer is finished and before its caller has read it.
            _ = oracle.addMessageLifecycleActivityObserver(for: later.queryID) { event in
                guard event.kind == .finalizationCompleted else { return }
                let unrelated = UUID()
                oracle.pinSession(unrelated)
                oracle.unpinSession(unrelated)
            }
            try await turns.submit(later, to: fixture.stream)
            await fixture.stream.yield(ChatStreamOutput(text: "Later answer", reasoning: nil, tokens: ChatTokenInfo()))
            await fixture.stream.yield(ChatStreamOutput(text: "", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
            await fixture.stream.finish()

            let reply = try await turns.outcome(of: later.call).get()
            XCTAssertEqual(reply.objectValue?["response"]?.stringValue, "Later answer")
            XCTAssertFalse(oracle.isSessionPinnedForTesting(chat.id))
        }

        func testExplicitAgentLogAndFollowUpFindAnUnlistedChat() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "unlisted-agent")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let agents = fixture.window.agentModeViewModel
            let owner = UUID()
            let session = await agents.ensureSessionReady(tabID: fixture.tabID)
            _ = agents.test_installPersistentSessionBinding(sessionID: owner, on: session)
            await startAgentRun(fixture.runID, in: fixture)

            let answer = StoredMessage(isUser: false, rawText: "Earlier answer", sequenceIndex: 0)
            let chat = ChatSession(
                workspaceID: fixture.workspaceID,
                composeTabID: fixture.tabID,
                agentModeSessionID: owner,
                agentModeRunID: fixture.runID,
                messages: [answer]
            )
            _ = try await oracle.autosaveSession(chat)
            let args: [String: Value] = ["chat_id": .string(chat.shortID)]
            do {
                _ = try await oracle.tool_oracleChatLog(args: args, tabID: fixture.tabID, agentModeSessionID: owner, agentModeRunID: UUID())
                XCTFail("A sibling run read the answer")
            } catch {
                XCTAssertTrue("\(error)".contains("not found"))
            }
            let log = try? await oracle.tool_oracleChatLog(args: args, tabID: fixture.tabID, agentModeSessionID: owner, agentModeRunID: fixture.runID)
            XCTAssertEqual(log?["messages"]?.arrayValue?.first?.objectValue?["text"]?.stringValue, "Earlier answer")
            XCTAssertNil(oracle.resolveSession(id: chat.shortID))

            let turns = makeTurnDriver(for: fixture)
            fixture.answerWith("Next answer")
            let followUp: [String: Value] = ["message": .string("Continue"), "chat_id": .string(chat.shortID)]
            let unowned = try await turns.outcome(of: turns.call(followUp))
            XCTAssertThrowsError(try unowned.get()) { XCTAssertTrue("\($0)".contains("different Agent Mode owner")) }
            XCTAssertNil(oracle.resolveSession(id: chat.shortID))

            let reply = try await turns.outcome(of: turns.call(followUp, through: MCPWindowToolName.askOracle)).get()
            XCTAssertEqual(reply.objectValue?["response"]?.stringValue, "Next answer")
            XCTAssertEqual(oracle.messagesSnapshot(for: chat.id).map(\.content), ["Earlier answer", "Continue", "Next answer"])
        }

        func testTabSwitchKeepsTheLoadedTranscriptUntilDisplay() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "switch-unload")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let prompts = fixture.window.promptManager
            let other = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Other tab")
            let tabID = try XCTUnwrap(other).id
            let answer = StoredMessage(isUser: false, rawText: "Saved answer", sequenceIndex: 0)
            let chat = ChatSession(workspaceID: fixture.workspaceID, composeTabID: tabID, messages: [answer])
            var stub = chat.listStub()
            stub.fileURL = try await oracle.autosaveSession(chat)
            oracle.sessions.append(stub)

            // Trigger the same unload as an outgoing autosave while the new tab is opening.
            oracle.pinSession(fixture.sessionID)
            let promptID = UUID()
            let unload = prompts.$activeComposeTabID.first { $0 == tabID }
                .sink { _ in
                    oracle.unpinSession(fixture.sessionID)
                    if let index = oracle.sessions.firstIndex(where: { $0.id == chat.id }) {
                        oracle.sessions[index].selectedPromptIDs = [promptID]
                    }
                }
            defer { unload.cancel() }

            await oracle.switchToSession(chat.id)
            XCTAssertFalse(oracle.isSessionPinnedForTesting(fixture.sessionID))
            XCTAssertEqual(oracle.currentSessionID, chat.id)
            XCTAssertEqual(oracle.messages.map(\.content), ["Saved answer"])
            XCTAssertEqual(prompts.selectedPromptIDsForChat, [promptID])
            XCTAssertNil(oracle.sessionSwitchInProgressID)
            XCTAssertFalse(oracle.isSessionPinnedForTesting(chat.id))
        }

        func testRepeatedStubLoadKeepsTheLiveEdit() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "repeated-stub")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let answer = StoredMessage(isUser: false, rawText: "Saved", sequenceIndex: 0)
            let chat = ChatSession(workspaceID: fixture.workspaceID, composeTabID: fixture.tabID, messages: [answer])
            var stub = chat.listStub()
            stub.fileURL = try await oracle.autosaveSession(chat)
            oracle.sessions.append(stub)

            let first = await oracle.ensureSessionLoadedForBackground(stub)
            XCTAssertEqual(first?.messages.first?.rawText, "Saved")
            oracle.updateMessage(withId: answer.id) { $0.updateContent("Edited") }

            let second = await oracle.ensureSessionLoadedForBackground(stub)
            XCTAssertEqual(second?.id, chat.id)
            XCTAssertEqual(oracle.messagesSnapshot(for: chat.id).first?.content, "Edited")
        }

        func testMissingTranscriptPreventsActivationAndRename() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "missing-transcript")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let manager = fixture.window.workspaceManager
            let workspace = try XCTUnwrap(manager.activeWorkspace)
            let folder = try WorkspaceSessionLocation(workspace, root: fixture.storageRoot, family: "Chats").primary
            var stub = ChatSession(workspaceID: workspace.id, composeTabID: fixture.tabID, name: "Original", messageCount: 1)
            stub.fileURL = folder.appendingPathComponent("ChatSession-\(stub.id).json")
            oracle.sessions.append(stub)
            manager.setActiveChatSessionID(fixture.sessionID, forTabID: fixture.tabID)

            do {
                try await oracle.locateOrCreateChat(stub.id.uuidString, desiredName: "Replacement", tabID: fixture.tabID)
                XCTFail("Expected the missing transcript to prevent activation")
            } catch let error as ChatToolError {
                XCTAssertEqual(error.code, .internalError)
            }
            XCTAssertEqual(oracle.sessions.first { $0.id == stub.id }?.name, "Original")
            XCTAssertEqual(oracle.currentSessionID, fixture.sessionID)
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), fixture.sessionID)

            await oracle.switchToSession(stub.id)
            XCTAssertEqual(oracle.currentSessionID, fixture.sessionID)
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), fixture.sessionID)
        }

        /// With a chat's ID, a new run reads and continues what an earlier run of its session asked. Without one, it starts a new chat.
        func testANewRunUsesItsSessionsEarlierChatOnlyByID() async throws {
            let group = [AIModel.openaiCustom(name: "extra").rawValue]
            for (extra, tool) in [([], MCPWindowToolName.askOracle), (group, MCPWindowToolName.askOracle), ([], MCPWindowToolName.oracleSend)] {
                let label = "\(1 + extra.count) Oracles, \(tool)"
                let (fixture, turns) = try await makeAnsweringOracles(for: MCPWindowToolName.askOracle)
                let oracle = fixture.window.oracleViewModel
                fixture.configureRoster(extra)

                let earlier = try await turns.ask("First")
                await startNextRun(in: fixture)
                let separate = try await turns.ask("Without an ID")
                XCTAssertNotEqual(separate, earlier, label)

                let runID = await startNextRun(in: fixture)
                let read = turns.call(["chat_id": .string(earlier)], through: MCPWindowToolName.oracleChatLog)
                let log = try await turns.outcome(of: read).get()
                XCTAssertEqual(Self.answers(in: log), ["Answer"], label)
                // The run has its own chat, and the window already shows the one that it continues.
                _ = try await turns.ask("In its own chat")
                try await oracle.switchToSession(XCTUnwrap(oracle.resolveSession(id: earlier)).id, setActiveForTab: false)
                // oracle_send asks as the agent only on a connection of an agent's run.
                await ServerNetworkManager.shared.setRunPurpose(tool == MCPWindowToolName.oracleSend ? .agentModeRun : .unknown, for: fixture.connectionID)
                let continued = try await turns.ask("Second", in: earlier, through: tool)
                await ServerNetworkManager.shared.setRunPurpose(.unknown, for: fixture.connectionID)
                XCTAssertEqual(continued, earlier, label)
                let next = try await turns.ask("Third")
                XCTAssertEqual(next, earlier, "\(label): the run stays in the chat that it continued")

                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                let chat = try XCTUnwrap(oracle.resolveSession(id: earlier), label)
                let ids = chat.oracleGroup?.members.map(\.chatID) ?? [chat.id]
                XCTAssertEqual(ids.count, 1 + extra.count, label)
                for id in ids {
                    let saved = try await turns.readChat(id)
                    XCTAssertEqual(saved.messages.filter(\.isUser).map(\.rawText), ["First", "Second", "Third"], label)
                    XCTAssertEqual(saved.agentModeRunID, runID, label)
                }
            }
        }

        func testANewRunIsToldOnceAboutItsSessionsEarlierChat() async throws {
            for extra in [[], [AIModel.openaiCustom(name: "extra").rawValue]] {
                let label = "\(1 + extra.count) Oracles"
                let (fixture, turns) = try await makeAnsweringOracles(for: MCPWindowToolName.askOracle)
                let oracle = fixture.window.oracleViewModel
                fixture.configureRoster(extra)
                func ask(
                    _ question: String, _ more: [String: Value] = [:], through tool: String = MCPWindowToolName.askOracle
                ) async throws -> (chat: ChatSession, hint: String?) {
                    let call = turns.call(more.merging(["message": .string(question)]) { $1 }, through: tool)
                    let reply = try await turns.outcome(of: call).get().objectValue
                    await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                    let chat = try oracle.resolveSession(id: XCTUnwrap(reply?["chat_id"]?.stringValue))
                    return try (XCTUnwrap(chat, label), reply?["follow_up_hint"]?.stringValue)
                }
                func questions(in chat: ChatSession) async throws -> [String] {
                    try await turns.readChat(chat.id).messages.filter(\.isUser).map(\.rawText)
                }
                func logError() async throws -> String {
                    let outcome = try await turns.outcome(of: turns.call([:], through: MCPWindowToolName.oracleChatLog))
                    guard case let .failure(error) = outcome else { return "no error" }
                    return error.localizedDescription
                }

                let first = try await ask("First")
                XCTAssertNil(first.hint, label)
                await startNextRun(in: fixture)
                let second = try await ask("Second")
                XCTAssertEqual(
                    second.hint,
                    "This run started a new Oracle chat, which doesn't include your earlier conversation. You can continue your previous Oracle chat in this tab by setting `chat_id` to `\(first.chat.id)`.",
                    label
                )
                var asked = try await questions(in: second.chat)
                XCTAssertEqual(asked, ["Second"], label)
                let continued = try await ask("Third", ["chat_id": .string(first.chat.id.uuidString)])
                XCTAssertNil(continued.hint, label)
                asked = try await questions(in: first.chat)
                XCTAssertEqual(asked, ["First", "Third"], label)

                await startNextRun(in: fixture)
                if extra.isEmpty {
                    // The run asked for this chat, although it's empty now.
                    await oracle.ensureSessionMessagesLoaded(first.chat.id)
                    for message in oracle.messagesSnapshot(for: first.chat.id) {
                        await oracle.removeMessage(message.id, from: first.chat.id)
                    }
                    await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                    let named = try await ask("In the emptied chat", ["chat_id": .string(first.chat.id.uuidString)])
                    XCTAssertNil(named.hint, label)
                }
                let deliberate = try await ask("Fourth", ["new_chat": .bool(true)])
                XCTAssertNil(deliberate.hint, label)
                // The run hasn't had its hint yet, so it would get one here if a chat that it already has counted as new.
                let followUp = try await ask("Fifth")
                XCTAssertEqual(followUp.chat.id, deliberate.chat.id, label)
                XCTAssertNil(followUp.hint, label)

                await startNextRun(in: fixture)
                let told = try await logError()
                XCTAssertEqual(
                    told,
                    "This run has no Oracle chat yet, and you can read or continue your previous Oracle chat in this tab by setting `chat_id` to `\(deliberate.chat.id)`.",
                    label
                )
                let again = try await logError()
                XCTAssertEqual(again, "No chats found in the current tab", label)
                let afterLog = try await ask("Sixth")
                XCTAssertNil(afterLog.hint, label)
                asked = try await questions(in: afterLog.chat)
                XCTAssertEqual(asked, ["Sixth"], label)

                // Only ask_oracle gives the hint. oracle_send asks as the agent only on a connection of an agent's run.
                await startNextRun(in: fixture)
                await ServerNetworkManager.shared.setRunPurpose(.agentModeRun, for: fixture.connectionID)
                let sent = try await ask("Seventh", through: MCPWindowToolName.oracleSend)
                await ServerNetworkManager.shared.setRunPurpose(.unknown, for: fixture.connectionID)
                XCTAssertNil(sent.hint, label)
            }
        }

        func testANewRunIsToldOnlyAboutAChatThatItCanContinue() async throws {
            let (fixture, turns) = try await makeAnsweringOracles(for: MCPWindowToolName.askOracle)
            let oracle = fixture.window.oracleViewModel
            let session = await fixture.window.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
            let owner = try XCTUnwrap(session.activeAgentSessionID)
            func checkLog(_ label: String, says expected: String = "No chats found in the current tab") async throws {
                let outcome = try await turns.outcome(of: turns.call([:], through: MCPWindowToolName.oracleChatLog))
                XCTAssertThrowsError(try outcome.get(), label) { XCTAssertEqual($0.localizedDescription, expected, label) }
            }
            func group(of chats: [UUID]) -> OracleGroupMembership {
                .init(groupID: UUID(), members: chats.map { .init(chatID: $0, modelRaw: "model") })
            }
            let running = group(of: [UUID(), UUID()])
            oracle.pinOracleGroup(running)
            defer { oracle.releaseOracleGroup(running) }
            let cases: [(label: String, change: (inout ChatSession) -> Void)] = [
                ("another session's chat", { $0.agentModeSessionID = UUID() }),
                ("a fork that the agent hasn't continued", { $0.agentModeRunID = nil }),
                ("a chat without an owner", { ($0.agentModeSessionID, $0.agentModeRunID) = (nil, nil) }),
                ("a chat of another tab", { $0.composeTabID = UUID() }),
                ("a chat of another workspace", { $0.workspaceID = UUID() }),
                ("an empty chat", { $0.messages = [] }),
                ("a chat without its file", { $0.fileURL = $0.fileURL?.appendingPathExtension("gone") }),
                ("a group that lacks a chat", { $0.oracleGroup = group(of: [$0.id, UUID()]) })
            ]
            for (label, change) in cases {
                _ = try await addSavedChat(label, ownedBy: owner, runID: UUID(), in: fixture)
                change(&oracle.sessions[oracle.sessions.count - 1])
                try await checkLog(label)
            }
            // Adds a group whose chats could all be continued.
            func addChats(of group: OracleGroupMembership) async throws {
                for member in group.members {
                    _ = try await addSavedChat("Answer", id: member.chatID, ownedBy: owner, runID: UUID(), group: group, in: fixture)
                }
            }
            try await addChats(of: running)
            try await checkLog("a group that is answering")
            let emptyFirst = group(of: [UUID(), UUID()])
            try await addChats(of: emptyFirst)
            let firstChat = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == emptyFirst.members[0].chatID })
            oracle.sessions[firstChat].messages = []
            try await checkLog("a group whose first chat is empty")

            let held = OracleControlledStream()
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in await held.makeStream() }
            let answering = try await addSavedChat("a chat that is answering", ownedBy: owner, runID: UUID(), in: fixture)
            await oracle.sendMessage("Question", sessionID: answering.id, overrideModel: fixture.model)
            XCTAssertTrue(oracle.isSessionStreaming(answering.id))
            try await checkLog("a chat that is answering")

            let usable = try await addSavedChat("usable", ownedBy: owner, runID: UUID(), in: fixture)
            oracle.sessions[oracle.sessions.count - 1].savedAt = .distantPast
            await startAgentRun(UUID(), in: fixture)
            try await checkLog("a caller whose run has ended")
            await startAgentRun(fixture.runID, in: fixture)
            try await checkLog(
                "newer chats that it can't continue",
                says: "This run has no Oracle chat yet, and you can read or continue your previous Oracle chat in this tab by setting `chat_id` to `\(usable.id)`."
            )
            await oracle.cancelAllActiveSessionStreams(skipPartialParseAndSave: true)
            await held.finish()
        }

        /// Another window's agent continues a chat in a new run, so the file names a newer run than this window's row.
        func testAListedChatOpensWithTheNewerRunOfItsFileOrItsRow() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "newer-run")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            func listChat() async throws -> ChatSession {
                var chat = ChatSession(
                    workspaceID: fixture.workspaceID, composeTabID: fixture.tabID, agentModeSessionID: UUID(), agentModeRunID: UUID(),
                    messages: [StoredMessage(isUser: false, rawText: "Earlier", sequenceIndex: 0)]
                )
                chat.fileURL = try await oracle.autosaveSession(chat)
                oracle.sessions.append(chat.listStub())
                return chat.listStub()
            }

            let listed = try await listChat()
            var inOtherWindow = try await oracle.chatData.loadChatSession(from: XCTUnwrap(listed.fileURL))
            inOtherWindow.agentModeRunID = UUID()
            _ = try await oracle.chatData.saveChatSession(inOtherWindow, for: workspace)
            let opened = await oracle.ensureSessionLoadedForBackground(listed)
            XCTAssertEqual(opened?.messages.map(\.rawText), ["Earlier"])
            XCTAssertEqual(opened?.agentModeRunID, inOtherWindow.agentModeRunID)

            var unsaved = try await listChat()
            unsaved.agentModeRunID = UUID()
            oracle.sessions[oracle.sessions.count - 1] = unsaved
            let openedUnsaved = await oracle.ensureSessionLoadedForBackground(unsaved)
            XCTAssertEqual(openedUnsaved?.messages.map(\.rawText), ["Earlier"])
            XCTAssertEqual(openedUnsaved?.agentModeRunID, unsaved.agentModeRunID, "This window's own change isn't saved yet")
        }

        /// The refusal for a chat of another session is the one for a chat that doesn't exist, so it doesn't tell which chats exist.
        func testAChatOutsideTheAgentsReachIsRefused() async throws {
            let (fixture, turns) = try await makeAnsweringOracles(for: MCPWindowToolName.askOracle)
            let oracle = fixture.window.oracleViewModel
            let session = await fixture.window.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
            let owner = try XCTUnwrap(session.activeAgentSessionID)
            func addChat(sessionID: UUID?, runID: UUID?, tabID: UUID? = nil) -> UUID {
                let chat = ChatSession(
                    workspaceID: fixture.workspaceID, composeTabID: tabID ?? fixture.tabID,
                    agentModeSessionID: sessionID, agentModeRunID: runID,
                    messages: [StoredMessage(isUser: false, rawText: "Earlier", sequenceIndex: 0)]
                )
                oracle.sessions.append(chat)
                return chat.id
            }
            func checkRefused(_ label: String, _ chatID: UUID, as reason: String = "not found") async throws {
                for tool in [MCPWindowToolName.askOracle, MCPWindowToolName.oracleChatLog] {
                    var args: [String: Value] = ["chat_id": .string(chatID.uuidString)]
                    if tool == MCPWindowToolName.askOracle {
                        args["message"] = .string("Question")
                    }
                    let outcome = try await turns.outcome(of: turns.call(args, through: tool))
                    XCTAssertThrowsError(try outcome.get(), "\(tool), \(label)") {
                        XCTAssertEqual($0.localizedDescription, "Chat with ID '\(chatID)' \(reason)", "\(tool), \(label)")
                    }
                }
            }

            try await checkRefused("no such chat", UUID())
            try await checkRefused("another session", addChat(sessionID: UUID(), runID: UUID()))
            try await checkRefused("another session, in another tab", addChat(sessionID: UUID(), runID: UUID(), tabID: UUID()))
            try await checkRefused("no owner", addChat(sessionID: nil, runID: nil))
            try await checkRefused("no session", addChat(sessionID: nil, runID: fixture.runID))
            let ownInAnotherTab = addChat(sessionID: owner, runID: UUID(), tabID: UUID())
            try await checkRefused("its own chat, in another tab", ownInAnotherTab, as: "belongs to a different tab")

            // The call's run is no longer the one that the tab's session is running.
            await startAgentRun(UUID(), in: fixture)
            try await checkRefused("a run that isn't the session's current one", addChat(sessionID: owner, runID: UUID()))
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            for (tool, isLoaded) in [
                (MCPWindowToolName.askOracle, true), (MCPWindowToolName.askOracle, false),
                (MCPWindowToolName.oracleChatLog, true), (MCPWindowToolName.oracleChatLog, false)
            ] {
                // The list still has the call's run, and the file has the newer one.
                let chat = try await addSavedChat("Earlier", ownedBy: owner, runID: fixture.runID, isLoaded: isLoaded, in: fixture)
                var newer = try await turns.readChat(chat.id)
                newer.agentModeRunID = UUID()
                _ = try await oracle.chatData.saveChatSession(newer, for: workspace)
                var args: [String: Value] = ["chat_id": .string(chat.id.uuidString)]
                if tool == MCPWindowToolName.askOracle {
                    args["message"] = .string("Question")
                }
                let outcome = try await turns.outcome(of: turns.call(args, through: tool))
                XCTAssertThrowsError(try outcome.get(), "\(tool), loaded: \(isLoaded)") {
                    XCTAssertEqual($0.localizedDescription, "Chat with ID '\(chat.id)' not found", "\(tool), loaded: \(isLoaded)")
                }
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                let saved = try await turns.readChat(chat.id)
                XCTAssertEqual(saved.agentModeRunID, newer.agentModeRunID, "\(tool), loaded: \(isLoaded)")
            }
            XCTAssertTrue(turns.submissions.messages.isEmpty)
        }

        /// Two chats of a tab can share a short ID, and one of them need not be in the window's list. If the saved chats can't be
        /// searched, a listed chat may not be the only one either. A full ID still finds its chat.
        func testAShortIDThatTwoChatsShareIsRefused() async throws {
            let (fixture, turns) = try await makeAnsweringOracles(for: MCPWindowToolName.askOracle)
            let oracle = fixture.window.oracleViewModel
            let session = await fixture.window.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
            let owner = try XCTUnwrap(session.activeAgentSessionID)
            let cases = [([true, true], false), ([true, false], false), ([false, false], false), ([true, false], true)]
            for (index, (listed, searchFails)) in cases.enumerated() {
                let label = "\(listed), search fails: \(searchFails)"
                let shortID = "shared-\(index)"
                var chats: [ChatSession] = []
                for (isListed, runID) in zip(listed, [UUID(), fixture.runID]) {
                    let chat = try await addSavedChat(
                        "Answer \(chats.count)", ownedBy: owner, runID: runID, shortID: shortID, isListed: isListed, in: fixture
                    )
                    chats.append(chat)
                }
                let urls = try chats.map { try XCTUnwrap($0.fileURL) }
                let files = try urls.map { try Data(contentsOf: $0) }
                // A folder with the name of a chat's file can't be listed as a chat.
                let stray = urls[0].deletingLastPathComponent().appendingPathComponent("ChatSession-\(UUID().uuidString).json")
                if searchFails {
                    try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: false)
                }
                for tool in [MCPWindowToolName.askOracle, MCPWindowToolName.oracleChatLog] {
                    var args: [String: Value] = ["chat_id": .string(shortID)]
                    if tool == MCPWindowToolName.askOracle {
                        args["message"] = .string("Question")
                    }
                    let outcome = try await turns.outcome(of: turns.call(args, through: tool))
                    XCTAssertThrowsError(try outcome.get(), "\(tool), \(label)") {
                        let reason = searchFails ? "could not be searched" : "matches more than one chat"
                        XCTAssertTrue($0.localizedDescription.contains(reason), "\(tool), \(label): \($0)")
                        XCTAssertTrue($0.localizedDescription.contains("Use the chat's full ID."), "\(tool), \(label): \($0)")
                    }
                }
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                for (number, chat) in chats.enumerated() {
                    let read = turns.call(["chat_id": .string(chat.id.uuidString)], through: MCPWindowToolName.oracleChatLog)
                    let log = try await turns.outcome(of: read).get()
                    XCTAssertEqual(Self.answers(in: log), ["Answer \(number)"], label)
                    XCTAssertEqual(try Data(contentsOf: urls[number]), files[number], label)
                }
                if searchFails {
                    try FileManager.default.removeItem(at: stray)
                }
            }
            XCTAssertTrue(turns.submissions.messages.isEmpty)
        }

        /// While an earlier run's chat loads or the window opens it, the tool can be stopped, the session can start another run, or
        /// the tab can get another active chat. The chat then keeps its run. After a stop, the run's next question stays in the
        /// run's own chat.
        func testACallThatEndsWhileAnEarlierChatLoadsLeavesThatChatAlone() async throws {
            enum End { case stop, newRun, otherChat }
            let cases: [(extra: [String], end: End, isOpening: Bool, isPrimaryContinued: Bool)] = [
                ([], .stop, false, false), ([], .newRun, false, false), (["extra"], .stop, false, false), (["extra"], .newRun, false, false),
                (["extra"], .stop, true, false), (["extra"], .newRun, true, false), (["extra"], .otherChat, true, false),
                (["extra"], .newRun, true, true)
            ]
            for (extra, end, isOpening, isPrimaryContinued) in cases {
                let label = "\(1 + extra.count) Oracles, \(end), opening: \(isOpening), primary continued: \(isPrimaryContinued)"
                let (fixture, turns) = try await makeAnsweringOracles(for: MCPWindowToolName.askOracle)
                let oracle = fixture.window.oracleViewModel
                fixture.configureRoster(extra.map { AIModel.openaiCustom(name: $0).rawValue })
                let earlier = try await turns.ask("First")
                let nextRunID = await startNextRun(in: fixture)
                let own = try await turns.ask("In its own chat")
                // Showing two other chats unloads the earlier one.
                let other = try await addSavedChat("Other", ownedBy: UUID(), runID: UUID(), in: fixture)
                for shown in [other.id, fixture.sessionID] {
                    await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                    await oracle.switchToSession(shown, setActiveForTab: false)
                }
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                let chat = try XCTUnwrap(oracle.resolveSession(id: earlier), label)
                let ids = chat.oracleGroup?.members.map(\.chatID) ?? [chat.id]
                XCTAssertEqual(ids.count, 1 + extra.count, label)
                XCTAssertTrue(chat.isListStub && oracle.messagesSnapshot(for: chat.id).isEmpty, label)
                var runIDs = ids.map { _ in fixture.runID }
                if isPrimaryContinued {
                    // The caller is checked against every member, not only the first.
                    runIDs[0] = nextRunID
                    var primary = try await turns.readChat(ids[0])
                    primary.agentModeRunID = nextRunID
                    let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                    _ = try await oracle.chatData.saveChatSession(primary, for: workspace)
                }
                let session = await fixture.window.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
                let manager = fixture.window.workspaceManager
                let ownID = try XCTUnwrap(oracle.resolveSession(id: own), label).id
                let asked = turns.submissions.messages.count

                @MainActor
                func interrupt() {
                    switch end {
                    case .stop: fixture.window.mcpServer.cancelActiveTool()
                    case .newRun: session.installRunID(UUID())
                    case .otherChat: manager.setActiveChatSessionID(ownID, forTabID: fixture.tabID)
                    }
                }
                var load: AnyCancellable?
                if isOpening {
                    load = oracle.$currentSessionID.first { $0 == chat.id }.sink { _ in interrupt() }
                } else if extra.isEmpty {
                    load = oracle.$sessions.first { $0.contains { $0.id == chat.id && !$0.isListStub } }.sink { _ in interrupt() }
                } else {
                    oracle.setOracleTurnObserverForTesting { id, checkpoint in
                        if case .groupMemberLoaded = checkpoint, id == ids[1] {
                            interrupt()
                        }
                    }
                }
                let call = turns.call(["message": .string("Second"), "chat_id": .string(earlier)], through: MCPWindowToolName.askOracle)
                let outcome = try await turns.outcome(of: call)
                load?.cancel()
                oracle.setOracleTurnObserverForTesting(nil)
                if end == .stop {
                    assertToolCancelled(outcome, label)
                } else {
                    XCTAssertThrowsError(try outcome.get(), label)
                }
                if !isOpening {
                    XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), ownID, label)
                }
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                XCTAssertEqual(turns.submissions.messages.count, asked, label)
                for (id, runID) in zip(ids, runIDs) {
                    let saved = try await turns.readChat(id)
                    XCTAssertEqual(saved.agentModeRunID, runID, label)
                    XCTAssertEqual(saved.messages.filter(\.isUser).map(\.rawText), ["First"], label)
                }
                if end == .stop {
                    let next = try await turns.ask("Third")
                    XCTAssertEqual(next, own, label)
                }
            }
        }

        /// The file of a run's own chat can name another run of the session. Only a call with the chat's ID may use it then. The
        /// refusal of a call without one asks for `new_chat`, which keeps the question out of the run's older chat too. A stopped
        /// call still ends as stopped. If this window then saves its own changes, the file keeps the newest run.
        func testAQuestionWithoutAnIDDoesNotTakeOverAnotherRunsChat() async throws {
            enum State { case shown, left, unsaved }
            let ask = MCPWindowToolName.askOracle
            let cases: [(tool: String, extra: [String], state: State, isStopped: Bool)] = [
                (ask, [], .shown, false), (ask, [], .left, false), (ask, [], .unsaved, false), (ask, [], .shown, true),
                (MCPWindowToolName.oracleChatLog, [], .shown, false),
                (ask, [AIModel.openaiCustom(name: "extra").rawValue], .shown, false)
            ]
            for (tool, extra, state, isStopped) in cases {
                let label = "\(tool), \(1 + extra.count) Oracles, \(state), stopped: \(isStopped)"
                let (fixture, turns) = try await makeAnsweringOracles(for: MCPWindowToolName.askOracle)
                let oracle = fixture.window.oracleViewModel
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                fixture.configureRoster(extra)
                let olderID = try await turns.ask("Older")
                let chatID = try await turns.ask("First", isNewChat: true)
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                let older = try XCTUnwrap(oracle.resolveSession(id: olderID), label)
                let chat = try XCTUnwrap(oracle.resolveSession(id: chatID), label)
                switch state {
                case .shown: break
                case .left: await leave(chat.id, in: fixture)
                case .unsaved:
                    let answer = try XCTUnwrap(oracle.messagesSnapshot(for: chat.id).last, label)
                    oracle.updateMessage(withId: answer.id) { $0.updateContent("Not saved yet") }
                }
                let otherRunID = UUID()
                let ids = chat.oracleGroup?.members.map(\.chatID) ?? [chat.id]
                func continueInAnotherWindow(runID: UUID) async throws {
                    for id in ids {
                        var saved = try await turns.readChat(id)
                        saved.agentModeRunID = runID
                        _ = try await oracle.chatData.saveChatSession(saved, for: workspace)
                    }
                }
                try await continueInAnotherWindow(runID: otherRunID)
                let asked = turns.submissions.messages.count

                let load = oracle.$sessions.first { $0.contains { $0.id == chat.id && $0.agentModeRunID == otherRunID } }.sink { _ in
                    if isStopped {
                        fixture.window.mcpServer.cancelActiveTool()
                    }
                }
                let call = turns.call(tool == ask ? ["message": .string("Without an ID")] : [:], through: tool)
                let outcome = try await turns.outcome(of: call)
                load.cancel()
                if isStopped {
                    assertToolCancelled(outcome, label)
                } else {
                    let refusal = extra.isEmpty
                        ? "Chat '\(chatID)' now belongs to another run of this session, so nothing was read or sent. Omit chat_id and set new_chat: true for a new conversation, or pass this chat's ID to continue it."
                        : OracleViewModel.oracleGroupUnavailable.message
                    XCTAssertThrowsError(try outcome.get(), label) { XCTAssertEqual($0.localizedDescription, refusal, label) }
                }
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                XCTAssertEqual(turns.submissions.messages.count, asked, label)
                for id in ids {
                    let saved = try await turns.readChat(id)
                    XCTAssertEqual(saved.agentModeRunID, otherRunID, label)
                }

                if state == .unsaved {
                    let newestRunID = UUID()
                    try await continueInAnotherWindow(runID: newestRunID)
                    await leave(chat.id, in: fixture)
                    let saved = try await turns.readChat(chat.id)
                    XCTAssertEqual(saved.messages.last?.rawText, "Not saved yet", label)
                    XCTAssertEqual(saved.agentModeRunID, newestRunID, label)
                }
                let next = try await turns.ask("In a new chat", isNewChat: true)
                XCTAssertFalse([olderID, chatID].contains(next), label)
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                for (id, question) in [(older.id, "Older"), (chat.id, "First")] {
                    let saved = try await turns.readChat(id)
                    XCTAssertEqual(saved.messages.filter(\.isUser).map(\.rawText), [question], label)
                }
                let continued = try await turns.ask("With its ID", in: chatID)
                XCTAssertEqual(continued, chatID, label)
            }
        }

        /// Another window's agent continues a chat whose messages are in memory here. The log and the next question have its answer,
        /// also if this window leaves the chat and shows it again before or after that.
        func testAChatInMemoryGetsTheAnswersOfAnotherWindow() async throws {
            for state in ChatInMemory.allCases {
                try await checkAnswersOfAnotherWindow(state)
            }
        }

        private enum ChatInMemory: CaseIterable {
            case shown, left, reopened, reopenedAfterwards
        }

        private func checkAnswersOfAnotherWindow(_ state: ChatInMemory) async throws {
            let label = "\(state)"
            let (fixture, turns) = try await makeAnsweringOracles(for: MCPWindowToolName.askOracle)
            let oracle = fixture.window.oracleViewModel
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let chatID = try await turns.ask("First")
            let id = try XCTUnwrap(oracle.resolveSession(id: chatID)).id
            func answerInAnotherWindow(_ answer: String, runID: UUID = UUID()) async throws {
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                if state != .shown {
                    await leave(id, in: fixture)
                }
                if state == .reopened {
                    await oracle.switchToSession(id)
                }
                XCTAssertFalse(oracle.messagesSnapshot(for: id).isEmpty, label)
                var chat = try await turns.readChat(id)
                chat.agentModeRunID = runID
                chat.messages.append(StoredMessage(isUser: false, rawText: answer, sequenceIndex: chat.messages.count))
                _ = try await oracle.chatData.saveChatSession(chat, for: workspace)
                if state == .reopenedAfterwards {
                    await oracle.switchToSession(id)
                }
                XCTAssertEqual(oracle.sessions.first { $0.id == id }?.isListStub, state == .left, label)
            }

            try await answerInAnotherWindow("Read elsewhere")
            let read = turns.call(["chat_id": .string(chatID)], through: MCPWindowToolName.oracleChatLog)
            let log = try await turns.outcome(of: read).get()
            XCTAssertEqual(Self.answers(in: log), ["Answer", "Read elsewhere"], label)

            try await answerInAnotherWindow("Continued elsewhere")
            _ = try await turns.ask("Second", in: chatID)
            let request = try XCTUnwrap(turns.submissions.messages.last).conversationMessages.map(\.content)
            XCTAssertTrue(request.contains { $0.contains("Continued elsewhere") }, "\(label): \(request)")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let saved = try await turns.readChat(id)
            XCTAssertEqual(saved.messages.map(\.rawText), ["First", "Answer", "Read elsewhere", "Continued elsewhere", "Second", "Answer"], label)
            XCTAssertEqual(saved.agentModeRunID, fixture.runID, label)

            try await answerInAnotherWindow("Later", runID: fixture.runID)
            let latest = try await turns.outcome(of: turns.call([:], through: MCPWindowToolName.oracleChatLog)).get()
            XCTAssertEqual(Self.answers(in: latest), ["Answer", "Read elsewhere", "Continued elsewhere", "Answer", "Later"], label)
        }

        func testAskOracleUsesOnlyTheAgentsOwnTab() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "own-tab")
            addTeardownBlock { await fixture.cleanup() }
            let server = fixture.window.mcpServer
            let prompts = fixture.window.promptManager
            let createdTab = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Shown")
            let shownTab = try XCTUnwrap(createdTab)
            await prompts.switchComposeTab(shownTab.id)
            server.setRequestMetadataOverrideForTesting(nil)
            let tools = await server.windowMCPTools
            let askOracle = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.askOracle })
            var askedIn: [UUID?] = []
            server.setOracleChatSendOverrideForTesting { _, _, context, _ in
                askedIn.append(context?.tabID)
                return ["chat_id": .string("own-tab"), "response": .string("ok")]
            }
            defer { server.setOracleChatSendOverrideForTesting(nil) }
            func refusal(on connectionID: UUID, naming tabID: UUID?) async -> String? {
                let named = tabID.map {
                    MCPServerViewModel.TabContextHint(tabID: $0, workspaceID: fixture.workspaceID, windowID: fixture.window.windowID)
                }
                do {
                    _ = try await ServerNetworkManager.$currentConnectionID.withValue(connectionID) {
                        try await ServerNetworkManager.$currentTabContextHint.withValue(named) {
                            try await askOracle(["message": .string("Question")])
                        }
                    }
                    return nil
                } catch {
                    return "\(error)"
                }
            }

            for named in [nil, fixture.tabID] {
                let refused = await refusal(on: fixture.connectionID, naming: named)
                XCTAssertNil(refused)
            }
            XCTAssertEqual(askedIn, [fixture.tabID, fixture.tabID], "The agent's tab is in the background")

            func binding(to tabID: UUID, runID: UUID?) -> MCPServerViewModel.TabContextSnapshot {
                .init(
                    tabID: tabID, windowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                    promptText: "", selection: StoredSelection(), selectedMetaPromptIDs: [], tabName: "Tab",
                    runID: runID, explicitlyBound: runID == nil
                )
            }
            for (label, binding, named) in [
                ("its own tab, but another named", binding(to: fixture.tabID, runID: UUID()), shownTab.id),
                ("closed tab", binding(to: UUID(), runID: UUID()), nil),
                ("a tab chosen without a run", binding(to: shownTab.id, runID: nil), nil),
                ("no tab", nil, nil), ("no tab, but a named one", nil, shownTab.id)
            ] {
                let connectionID = UUID()
                server.tabContextByConnectionID[connectionID] = binding
                let refused = await refusal(on: connectionID, naming: named) ?? "The question was asked"
                let reason = named == nil
                    ? "could not route ask_oracle to the active Agent Mode run"
                    : "ask_oracle works only in the agent's own tab, and this call named a tab or window. No question was asked."
                XCTAssertTrue(refused.contains(reason), "\(label): \(refused)")
                XCTAssertEqual(refused.contains("Retry"), named == nil, "\(label): \(refused)")
            }
            XCTAssertEqual(askedIn.count, 2)
        }

        func testFollowUpRefusesAChatThatCannotBeLoadedAndLeavesItsFile() async throws {
            for tool in [MCPWindowToolName.oracleSend, MCPWindowToolName.askOracle] {
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "unreadable-\(tool)")
                addTeardownBlock { await fixture.cleanup() }
                let oracle = fixture.window.oracleViewModel
                let manager = fixture.window.workspaceManager
                let prompts = fixture.window.promptManager
                let workspace = try XCTUnwrap(manager.activeWorkspace)
                let createdTab = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Other")
                let otherTab = try XCTUnwrap(createdTab)
                let owner = UUID()
                let agent = await startAgentRun(fixture.runID, in: fixture)
                _ = fixture.window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: owner, on: agent)
                let isOwned = tool == MCPWindowToolName.askOracle
                let chat = ChatSession(
                    workspaceID: fixture.workspaceID,
                    composeTabID: fixture.tabID,
                    agentModeSessionID: isOwned ? owner : nil,
                    agentModeRunID: isOwned ? fixture.runID : nil,
                    messages: [
                        StoredMessage(isUser: true, rawText: "Question", sequenceIndex: 0),
                        StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 1)
                    ]
                )
                let url = try await oracle.autosaveSession(chat)
                let original = try Data(contentsOf: url)
                let loaded = try await oracle.chatData.loadChatSession(id: chat.id, for: workspace)
                let damaged = try fixture.damageMessages(in: url)
                let header = try await oracle.chatData.loadChatSession(id: chat.id, for: workspace, stub: true)
                let turns = makeTurnDriver(for: fixture)

                enum Row { case none, listed, loaded }
                func call(chatID: UUID?, row: Row) -> Task<Value, Error> {
                    oracle.sessions.removeAll { $0.id == chat.id }
                    if row != .none {
                        oracle.sessions.append(header)
                    }
                    if row == .loaded {
                        oracle.refreshOracleChat(loaded)
                    }
                    manager.setActiveChatSessionID(chat.id, forTabID: fixture.tabID)
                    var arguments: [String: Value] = ["message": .string("Continue")]
                    arguments["chat_id"] = chatID.map { .string($0.uuidString) }
                    return turns.call(arguments, through: tool)
                }

                // The loaded chat comes last, because its messages stay in memory.
                for (chatID, row) in [(nil, Row.listed), (chat.id, .listed), (chat.id, .none), (nil, .loaded), (chat.id, .loaded)] {
                    for tabID in [fixture.tabID, otherTab.id] {
                        await prompts.switchComposeTab(tabID)
                        let label = "\(tool), foreground: \(tabID == fixture.tabID), chat_id: \(chatID != nil), row: \(row)"
                        let outcome = try await turns.outcome(of: call(chatID: chatID, row: row))
                        XCTAssertThrowsError(try outcome.get(), label) { error in
                            XCTAssertTrue("\(error)".contains("could not be loaded"), "\(label): \(error)")
                            XCTAssertTrue("\(error)".contains("has not been changed"), "\(label): \(error)")
                        }
                        await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                        XCTAssertTrue(turns.submissions.messages.isEmpty, label)
                        XCTAssertEqual(try Data(contentsOf: url), damaged, label)
                    }
                }

                try original.write(to: url)
                let retry = call(chatID: nil, row: .listed)
                try await turns.answer(chat.id, "Later")
                _ = try await turns.outcome(of: retry).get()
                let request = try XCTUnwrap(turns.submissions.messages.last).conversationMessages
                XCTAssertEqual(request.map(\.content), ["Question", "Answer", "<user_instructions>\nContinue\n</user_instructions>"], tool)
                let saved = try await savedMessages(of: chat.id, in: fixture)
                XCTAssertEqual(saved.map(\.rawText), ["Question", "Answer", "Continue", "Later"], tool)

                // A loaded chat without a file goes on, and its next save writes all of it.
                try FileManager.default.removeItem(at: url)
                let withoutFile = call(chatID: chat.id, row: .loaded)
                try await turns.answer(chat.id, "Written again")
                _ = try await turns.outcome(of: withoutFile).get()
                let written = try await savedMessages(of: chat.id, in: fixture)
                XCTAssertEqual(written.map(\.rawText), ["Question", "Answer", "Continue", "Written again"], tool)
            }
        }

        func testSendLoadsAListedChatAndRefusesItIfTheLoadFails() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "listed-only")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let chat = try await fixture.savedAnswer()
            let url = try XCTUnwrap(chat.fileURL)
            let original = try Data(contentsOf: url)
            let damaged = try fixture.damageMessages(in: url)
            oracle.sessions.append(chat.listStub())

            // An unavailable model writes its error to the chat without waiting for a provider.
            fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
            let refused = await oracle.sendMessage("Continue", sessionID: chat.id, overrideModel: .gpt5)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            XCTAssertNil(refused)
            XCTAssertTrue(oracle.messagesSnapshot(for: chat.id).isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), damaged)

            // Another window can save the first message after this window listed the chat.
            let index = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == chat.id })
            oracle.sessions[index].messageCount = 0
            try original.write(to: url)
            let accepted = await oracle.sendMessage("Continue", sessionID: chat.id, overrideModel: .gpt5)
            XCTAssertNotNil(accepted)
            let saved = try await savedMessages(of: chat.id, in: fixture)
            XCTAssertEqual(saved.dropLast().map(\.rawText), ["Earlier", "Continue"])
        }

        func testEmptyListedChatKeepsItsFirstTurnAndIsNoLongerBlank() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "empty-listed")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let chat = ChatSession(workspaceID: fixture.workspaceID, composeTabID: fixture.tabID, name: "Plan")
            _ = try await oracle.autosaveSession(chat)

            func openPlan() async throws -> UUID? {
                let header = try await oracle.chatData.loadChatSession(id: chat.id, for: workspace, stub: true)
                oracle.sessions.removeAll { $0.id == chat.id }
                oracle.sessions.append(header)
                return await oracle.startNewChatSession(name: "Plan", tabID: fixture.tabID, activateInUI: false)
            }
            let blank = try await openPlan()
            XCTAssertEqual(blank, chat.id)
            let turns = makeTurnDriver(for: fixture)
            _ = await oracle.sendMessage("Question", sessionID: chat.id, overrideModel: fixture.model)
            try await turns.answer(chat.id, "Answer")
            let saved = try await savedMessages(of: chat.id, in: fixture)
            XCTAssertEqual(saved.map(\.rawText), ["Question", "Answer"])

            let next = try await openPlan()
            XCTAssertNotEqual(next, chat.id)

            let file = try XCTUnwrap(oracle.sessions.first { $0.id == chat.id }?.fileURL)
            var deleted = ChatSession(workspaceID: fixture.workspaceID, composeTabID: fixture.tabID, name: "Deleted", messageCount: 0)
            deleted.fileURL = file.deletingLastPathComponent().appendingPathComponent("ChatSession-\(deleted.id).json")
            oracle.sessions.append(deleted)
            let replacement = await oracle.startNewChatSession(name: "Deleted", tabID: fixture.tabID, activateInUI: false)
            XCTAssertNotEqual(replacement, deleted.id)
        }

        func testBlankTabOrForkLeavesTheFileOfAnUneditedChatUnchanged() async throws {
            for forks in [false, true] {
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "unedited-chat")
                addTeardownBlock { await fixture.cleanup() }
                let oracle = fixture.window.oracleViewModel
                let chat = try await openOldChat(in: fixture)
                let file = try XCTUnwrap(chat.fileURL)
                // Another window picks another model, so its file is newer than the chat in this window.
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                let otherWindow = ChatDataService()
                var otherCopy = try await otherWindow.loadChatSession(from: file, for: workspace)
                otherCopy.preferredAIModel = "another-model"
                _ = try await otherWindow.saveChatSession(otherCopy, for: workspace)
                let original = try Data(contentsOf: file)

                if forks {
                    await oracle.forkChatSession(from: chat.messages[1].id, in: chat.id)
                    await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                } else {
                    try await openBlankTab(in: fixture)
                }
                XCTAssertNotEqual(oracle.currentSessionID, chat.id, "fork: \(forks)")
                XCTAssertEqual(try Data(contentsOf: file), original, "fork: \(forks)")
            }
        }

        func testForkSavesAnOriginalWhoseFirstSaveFailed() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "fork-unsaved")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            // The first chat after a workspace switch isn't saved when it's left for the first time.
            await oracle.loadSessionsFromWorkspace()
            let original = try XCTUnwrap(oracle.currentSessionID)
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let folder = try WorkspaceSessionLocation(workspace, root: fixture.storageRoot, family: "Chats").primary
            try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: folder)
            // An unavailable model adds a question and its error without waiting for a provider.
            fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
            _ = await oracle.sendMessage("Question", sessionID: original, overrideModel: .gpt5)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            XCTAssertNil(oracle.sessions.first { $0.id == original }?.fileURL, "A file in place of the folder makes the save fail")
            try FileManager.default.removeItem(at: folder)

            let messages = oracle.messagesSnapshot(for: original)
            try await oracle.forkChatSession(from: XCTUnwrap(messages.first).id, in: original)
            XCTAssertNotEqual(oracle.currentSessionID, original)
            let saved = try await savedMessages(of: original, in: fixture)
            XCTAssertEqual(saved.map(\.rawText), messages.map(\.content))
            XCTAssertEqual(saved.count, 2)
        }

        func testRenameChangesOnlyTheNameInTheFile() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "rename-only")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            oracle.renameSession(id: fixture.sessionID, newName: "Blank")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let blank = try await oracle.chatData.findSession(for: workspace, id: fixture.sessionID.uuidString)
            XCTAssertNil(blank, "A chat without a file waits for its first save")

            let chat = try await openOldChat(in: fixture)
            let file = try XCTUnwrap(chat.fileURL)
            oracle.renameSession(id: chat.id, newName: "Renamed")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let renamed = try await oracle.chatData.loadChatSession(from: file)
            XCTAssertEqual(renamed.name, "Renamed")
            XCTAssertEqual(renamed.savedAt, chat.savedAt)

            // The chat's row still has the old answer while the save with the new one is waiting.
            oracle.updateMessage(withId: chat.messages[1].id) { $0.updateContent("Edited answer") }
            oracle.autosaveChatHistory(for: chat.id)
            oracle.renameSession(id: chat.id, newName: "Renamed again")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let saved = try await oracle.chatData.loadChatSession(from: file)
            XCTAssertEqual(saved.name, "Renamed again")
            XCTAssertEqual(saved.messages.map(\.rawText), ["Question", "Edited answer"])
        }

        func testRemovingAMessageKeepsATurnFromAnotherWindow() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "remove-message")
            addTeardownBlock { await fixture.cleanup() }
            let chat = try await openOldChat(in: fixture)
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let otherWindow = ChatDataService()
            var otherCopy = try await otherWindow.loadChatSession(from: XCTUnwrap(chat.fileURL), for: workspace)
            otherCopy.messages.append(StoredMessage(isUser: true, rawText: "From another window", sequenceIndex: 2))
            _ = try await otherWindow.saveChatSession(otherCopy, for: workspace)

            await fixture.window.oracleViewModel.removeMessage(chat.messages[1].id, from: chat.id)
            let saved = try await savedMessages(of: chat.id, in: fixture)
            XCTAssertEqual(saved.map(\.rawText), ["Question", "From another window"])
        }

        func testDeletingAMessageDoesNotRedirectTheAgentsNextQuestion() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "delete-keeps-place")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let (agentID, runID) = (UUID(), UUID())
            let older = try await openOldChat(in: fixture, agentID: agentID, runID: runID)
            // The popover pins the chat it shows.
            oracle.pinSession(older.id)
            defer { oracle.unpinSession(older.id) }
            let newer = try await openOldChat(in: fixture, agentID: agentID, runID: runID)
            await change(newer.messages[1], of: newer, in: fixture)
            // While a chat of the user is in front, the agent's question goes to the agent's newest chat.
            let front = try await openOldChat(in: fixture)
            await oracle.removeMessage(older.messages[1].id, from: older.id)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            var next = try await nextQuestionsChat(in: fixture, agentID: agentID, runID: runID)
            XCTAssertEqual(next, newer.id, "After the delete")

            await oracle.loadSessionsFromWorkspace()
            await oracle.switchToSession(older.id)
            XCTAssertEqual(oracle.messages.map(\.content), ["Question"])
            await oracle.switchToSession(front.id)
            next = try await nextQuestionsChat(in: fixture, agentID: agentID, runID: runID)
            XCTAssertEqual(next, newer.id, "After the chat was opened again")

            await change(older.messages[0], of: older, in: fixture)
            next = try await nextQuestionsChat(in: fixture, agentID: agentID, runID: runID)
            XCTAssertEqual(next, older.id, "After a change to a message")
        }

        func testDeletingACopiedMessageChangesOnlyTheChatThatShowsIt() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "delete-after-fork")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let original = try await openOldChat(in: fixture)
            let question = original.messages[0].id
            let answer = original.messages[1].id
            await oracle.forkChatSession(from: answer, in: original.id)
            let fork = try XCTUnwrap(oracle.currentSessionID)
            XCTAssertNotEqual(fork, original.id)

            // The popover still shows the original, but the fork was the last to load the copied messages.
            await oracle.removeMessage(question, from: original.id)
            XCTAssertEqual(oracle.messagesSnapshot(for: original.id).map(\.content), ["Answer"])
            XCTAssertEqual(oracle.messagesSnapshot(for: fork).map(\.content), ["Question", "Answer"])

            // As after a relaunch, both chats come from their files. This time the original loads last.
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            await oracle.loadSessionsFromWorkspace()
            await oracle.switchToSession(fork)
            await oracle.switchToSession(original.id)
            XCTAssertEqual(oracle.messagesSnapshot(for: fork).map(\.id), [question, answer], "The fork is still in memory")
            await oracle.removeMessage(answer, from: fork)
            XCTAssertEqual(oracle.messagesSnapshot(for: original.id).map(\.content), ["Answer"])
            XCTAssertEqual(oracle.messagesSnapshot(for: fork).map(\.content), ["Question"])

            let savedOriginal = try await savedMessages(of: original.id, in: fixture)
            let savedFork = try await savedMessages(of: fork, in: fixture)
            XCTAssertEqual(savedOriginal.map(\.rawText), ["Answer"])
            XCTAssertEqual(savedFork.map(\.rawText), ["Question"])
        }

        func testForkCopiesTheChatThatShowsTheMessageNotTheActiveOne() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "fork-shown-chat")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let original = try await openOldChat(in: fixture)
            let question = original.messages[0].id
            let answer = original.messages[1].id
            // The popover pins the chat it shows. It shows the original all the time, while each new fork becomes
            // the active chat.
            oracle.pinSession(original.id)
            defer { oracle.unpinSession(original.id) }
            func forkOriginal() async throws -> UUID {
                let existing = oracle.sessions.map(\.id)
                await oracle.forkChatSession(from: answer, in: original.id)
                let fork = try XCTUnwrap(oracle.currentSessionID)
                XCTAssertFalse(existing.contains(fork), "The click made no fork")
                return fork
            }

            let first = try await forkOriginal()
            // The active chat has the answer too, but no longer the question, and it has another name.
            await oracle.removeMessage(question, from: first)
            oracle.renameSession(id: first, newName: "Other")
            let second = try await forkOriginal()
            XCTAssertEqual(oracle.sessions.first { $0.id == second }?.name, "\(original.name) (Forked)")
            // The active chat doesn't have the answer.
            await oracle.removeMessage(answer, from: second)
            let third = try await forkOriginal()

            XCTAssertEqual(oracle.messagesSnapshot(for: original.id).map(\.content), ["Question", "Answer"])
            let expected = [(first, ["Answer"]), (second, ["Question"]), (third, ["Question", "Answer"]), (original.id, ["Question", "Answer"])]
            for (chat, contents) in expected {
                let saved = try await savedMessages(of: chat, in: fixture)
                XCTAssertEqual(saved.map(\.rawText), contents)
            }
        }

        func testForksStartedTogetherAreBothOnDisk() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "two-forks")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let original = try await openOldChat(in: fixture)
            // The second fork starts while the first one waits for the original's save.
            let second = Task { await oracle.forkChatSession(from: original.messages[1].id, in: original.id) }
            let first = await oracle.forkChatSession(from: original.messages[0].id, in: original.id)
            let forks = await [first, second.value]

            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            await oracle.loadSessionsFromWorkspace()
            for (fork, contents) in zip(forks, [["Question"], ["Question", "Answer"]]) {
                let saved = try await savedMessages(of: XCTUnwrap(fork), in: fixture)
                XCTAssertEqual(saved.map(\.rawText), contents)
            }
        }

        func testAgentOwnsTheForkOfItsChatButGoesOnInTheOriginal() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "agent-fork")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let agent = UUID()
            let session = await startAgentRun(fixture.runID, in: fixture)
            _ = fixture.window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: agent, on: session)
            let original = try await openOldChat(in: fixture, agentID: agent, runID: fixture.runID)
            let turns = makeTurnDriver(for: fixture)

            let forked = await oracle.forkChatSession(from: original.messages[0].id, in: original.id)
            let fork = try XCTUnwrap(forked)
            let manager = fixture.window.workspaceManager
            XCTAssertEqual(oracle.currentSessionID, original.id)
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), original.id)
            // With a person's chat in front, the agent goes on in its run's newest chat. The fork is newer.
            await oracle.switchToSession(fixture.sessionID)
            let row = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == fork })
            oracle.sessions[row].savedAt = .distantFuture
            let next = turns.call(["message": .string("Next")], through: MCPWindowToolName.askOracle)
            try await turns.answer(original.id, "In the original")
            _ = try await turns.outcome(of: next).get()

            // As after a relaunch, both chats come from their files.
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            await oracle.loadSessionsFromWorkspace()
            let expected = [(original.id, ["Question", "Answer", "Next", "In the original"]), (fork, ["Question"])]
            for (chat, contents) in expected {
                let saved = try await turns.readChat(chat)
                XCTAssertEqual(saved.messages.map(\.rawText), contents)
                XCTAssertEqual(saved.agentModeSessionID, agent)
            }
        }

        func testMiddleEditIsSavedInAForkEvenIfTheWindowMovesOn() async throws {
            for (movesOn, agent) in [(false, nil), (true, nil), (false, UUID())] {
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "middle-edit")
                addTeardownBlock { await fixture.cleanup() }
                let oracle = fixture.window.oracleViewModel
                // An unavailable model adds a question and its error without waiting for a provider.
                fixture.window.promptManager.preferredModel = AIModel.gpt5.rawValue
                let original = try await openOldChat(in: fixture, agentID: agent)
                fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
                for question in ["Second", "Third"] {
                    _ = await oracle.sendMessage(question, sessionID: original.id)
                }
                let shown = oracle.messagesSnapshot(for: original.id)
                let other = fixture.sessionID
                let listed = Set(oracle.sessions.map(\.id))
                let watch = movesOn ? whenAForkAppears(in: oracle) { await oracle.switchToSession(other) } : nil
                defer { watch?.cancel() }

                let edit = MessageBubble.Edit(sessionID: original.id, messageID: shown[2].id, text: "Edited")
                let sent = await edit.submit(to: oracle, policy: .standard)
                let fork = try XCTUnwrap(oracle.sessions.first { !listed.contains($0.id) }).id
                XCTAssertEqual(sent, fork)
                if movesOn {
                    let moved = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                        oracle.currentSessionID == other && oracle.sessionSwitchInProgressID == nil
                    }
                    XCTAssertTrue(moved, "The window didn't show the other chat")
                } else {
                    XCTAssertEqual(oracle.currentSessionID, agent == nil ? fork : original.id)
                    XCTAssertNil(oracle.sessionSwitchInProgressID)
                    // The model gets the messages in memory.
                    XCTAssertEqual(oracle.messagesSnapshot(for: fork).filter(\.isUser).map(\.content), ["Question", "Edited"])
                }
                let saved = try await savedMessages(of: fork, in: fixture)
                XCTAssertEqual(saved.filter(\.isUser).map(\.rawText), ["Question", "Edited"])
                let savedOriginal = try await savedMessages(of: original.id, in: fixture)
                XCTAssertEqual(savedOriginal.map(\.rawText), shown.map(\.content))
                XCTAssertTrue(oracle.messagesSnapshot(for: other).isEmpty)
            }
        }

        func testEditStaysPendingWhileTheOriginalIsBeingSaved() async throws {
            for changesWorkspace in [false, true] {
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "pending-edit")
                addTeardownBlock { await fixture.cleanup() }
                let oracle = fixture.window.oracleViewModel
                let manager = fixture.window.workspaceManager
                let home = try XCTUnwrap(manager.activeWorkspace)
                // An unavailable model adds a question and its error without waiting for a provider.
                fixture.window.promptManager.preferredModel = AIModel.gpt5.rawValue
                let original = try await openOldChat(in: fixture)
                fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
                for question in ["Second", "Third"] {
                    _ = await oracle.sendMessage(question, sessionID: original.id)
                }
                await oracle.drainTrackedAutosaves(for: home.id)
                let edit = MessageBubble.Edit(
                    sessionID: original.id, messageID: oracle.messagesSnapshot(for: original.id)[2].id, text: "Edited"
                )

                let resumeSaves = try await holdFileSaves(in: fixture)
                defer { resumeSaves.signal() }
                var started = false
                let submission = Task {
                    started = true
                    return await edit.submit(to: oracle, policy: .standard)
                }
                let waiting = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) { started }
                XCTAssertTrue(waiting)
                if changesWorkspace {
                    // The save ends as soon as the workspace changes.
                    let other = manager.createWorkspace(name: "Other", repoPaths: [], ephemeral: true)
                    let change = manager.$activeWorkspaceID.first { $0 == other.id }.sink { _ in resumeSaves.signal() }
                    defer { change.cancel() }
                    await manager.switchWorkspace(to: other, saveState: false, reason: "pending edit")
                } else {
                    await oracle.switchToSession(fixture.sessionID)
                    resumeSaves.signal()
                }
                let sent = await submission.value
                XCTAssertNil(sent)
                if !changesWorkspace {
                    XCTAssertEqual(oracle.currentSessionID, fixture.sessionID)
                }

                await oracle.drainTrackedAutosaves(for: home.id)
                var questions: [[String]] = []
                for file in try await oracle.chatData.listChatSessions(for: home) {
                    try await questions.append(oracle.chatData.loadChatSession(from: file).messages.filter(\.isUser).map(\.rawText))
                }
                XCTAssertTrue(questions.contains(["Question", "Second", "Third"]), "\(questions)")
                XCTAssertFalse(questions.contains { $0.contains("Edited") }, "\(questions)")
                XCTAssertTrue(changesWorkspace || questions.contains(["Question"]), "The fork is saved: \(questions)")
            }
        }

        func testEditedFollowUpGoesOnlyToItsChatsOracle() async throws {
            for tool in [MCPWindowToolName.askOracle, MCPWindowToolName.oracleSend] {
                let (fixture, turns) = try await makeAnsweringOracles(for: tool)
                let oracle = fixture.window.oracleViewModel
                let prompts = fixture.window.promptManager
                let primary = AIModel.openaiCustom(name: "primary")
                let extra = AIModel.openaiCustom(name: "extra")
                let builtIn = AIModel.openaiCustom(name: "built-in")
                prompts.preferredModel = AIModel.openaiCustom(name: "earlier").rawValue
                fixture.configureRoster([extra.rawValue], primary: primary.rawValue)
                let chatID = try await turns.ask("Question", isNewChat: true, through: tool)
                _ = try await turns.ask("Second", in: chatID, through: tool)
                let group = try XCTUnwrap(oracle.resolveSession(id: chatID)?.oracleGroup, tool)
                let edited = group.members[1].chatID
                await oracle.switchToSession(edited)
                prompts.preferredModel = builtIn.rawValue
                XCTAssertNotEqual(oracle.currentSession?.preferredAIModel, builtIn.rawValue, "\(tool): the chat still has the earlier model")
                XCTAssertNil(prompts.modelFromCurrentChatPreset(), "\(tool): the preset leaves the choice to the built-in model")
                let preset = prompts.selectedChatPresetID

                func readGroup() async throws -> [ChatSession] {
                    await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                    var chats: [ChatSession] = []
                    for member in group.members {
                        try await chats.append(turns.readChat(member.chatID))
                    }
                    return chats
                }
                let originals = try await readGroup()
                for chat in originals {
                    XCTAssertEqual(chat.messages.map(\.rawText), ["Question", "Answer", "Second", "Answer"], tool)
                    XCTAssertEqual(chat.oracleLaneOutcome?.status, .completed, tool)
                }
                func submit(_ text: String, inPlaceOf question: StoredMessage) async throws -> UUID {
                    turns.submissions.models.removeAll()
                    turns.submissions.messages.removeAll()
                    let edit = MessageBubble.Edit(sessionID: edited, messageID: question.id, text: text)
                    let sent = await edit.submit(to: oracle, policy: .standard)
                    let target = try XCTUnwrap(sent, "\(tool): \(text) is still pending")
                    // Once no chat is answering, a question to any other Oracle has reached the transport too.
                    try await turns.wait(until: "\(text) has its answer") {
                        let messages = oracle.messagesSnapshot(for: target)
                        return oracle.answeringOracleLanes.isEmpty && !oracle.isAnySessionStreaming
                            && messages.last?.isFinalized == true && messages.dropLast().last?.content == text
                    }
                    return target
                }

                let fork = try await submit("Edited", inPlaceOf: originals[1].messages[2])
                XCTAssertEqual(turns.submissions.models, [extra.rawValue], tool)
                XCTAssertEqual(
                    turns.submissions.messages.map { $0.conversationMessages.last?.content },
                    [PromptPackagingService.wrappingUserInstructionsIfNeeded("Edited")], tool
                )
                let after = try await readGroup()
                for (chat, original) in zip(after, originals) {
                    XCTAssertEqual(chat.messages, original.messages, tool)
                    XCTAssertEqual(chat.oracleLaneOutcome, original.oracleLaneOutcome, tool)
                }
                let saved = try await turns.readChat(fork)
                XCTAssertEqual(saved.messages.map(\.rawText), ["Question", "Answer", "Edited", "Answer"], tool)
                XCTAssertEqual(saved.messages.prefix(2).map(\.id), originals[1].messages.prefix(2).map(\.id), tool)
                XCTAssertEqual(saved.messages.last?.modelName, extra.displayName, tool)
                XCTAssertNil(saved.oracleGroup, tool)
                XCTAssertNil(saved.oracleLaneOutcome, tool)
                XCTAssertEqual(saved.preferredAIModel, prompts.preferredModel, "\(tool): the send saves the window's model")
                XCTAssertNotEqual(saved.preferredAIModel, extra.rawValue, "\(tool): the Oracle isn't saved as the chat's model")

                // An edit of the first question restarts the chat it is in.
                await oracle.switchToSession(edited)
                let restarted = try await submit("Restarted", inPlaceOf: originals[1].messages[0])
                XCTAssertEqual(restarted, edited, tool)
                XCTAssertEqual(turns.submissions.models, [extra.rawValue], tool)
                XCTAssertEqual(prompts.preferredModel, builtIn.rawValue, tool)
                XCTAssertEqual(prompts.selectedChatPresetID, preset, tool)
            }
        }

        func testUnresolvableOracleLeavesTheEditPending() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "unresolvable-oracle")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let available = AIModel.openaiCustom(name: "oracle").rawValue
            // The built-in model could answer in every case.
            fixture.window.promptManager.preferredModel = AIModel.openaiCustom(name: "built-in").rawValue
            let chat = try await openOldChat(in: fixture)
            // An unavailable model adds a question and its error without waiting for a provider.
            fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
            _ = await oracle.sendMessage("Second", sessionID: chat.id, overrideModel: .gpt5)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let listed = oracle.sessions.map(\.id)
            let shown = oracle.messagesSnapshot(for: chat.id)
            XCTAssertEqual(shown.map(\.isUser), [true, false, true, false])

            for (name, firstID, secondID, secondModel, isProviderOn) in [
                ("missing member", UUID(), UUID(), available, true),
                ("broken group", chat.id, chat.id, available, true),
                ("invalid model", UUID(), chat.id, "codex_cli_unknown", true),
                ("unavailable provider", UUID(), chat.id, available, false)
            ] {
                let index = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == chat.id }, name)
                oracle.sessions[index].oracleGroup = OracleGroupMembership(groupID: UUID(), members: [
                    .init(chatID: firstID, modelRaw: available),
                    .init(chatID: secondID, modelRaw: secondModel)
                ])
                fixture.window.apiSettingsViewModel.isOpenAIKeyValid = isProviderOn

                // An edit of the first question would restart the chat, and an edit of the second would fork it.
                for question in shown.filter(\.isUser) {
                    let label = "\(name), \(question.content)"
                    let edit = MessageBubble.Edit(sessionID: chat.id, messageID: question.id, text: "Edited")
                    XCTAssertTrue(edit.canSubmit(to: oracle, policy: .standard), label)
                    let sent = await edit.submit(to: oracle, policy: .standard)
                    XCTAssertNil(sent, label)
                    XCTAssertEqual(oracle.sessions.map(\.id), listed, label)
                    XCTAssertEqual(oracle.messagesSnapshot(for: chat.id), shown, label)
                    XCTAssertFalse(oracle.isAnySessionStreaming, label)
                }
            }
        }

        func testReopeningABackgroundChatDoesNotUndoAnotherWindowsChanges() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "reopened-chat")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let chat = try await openOldChat(in: fixture)
            try await openBlankTab(in: fixture)
            // An unavailable model adds a question and its error without waiting for a provider.
            fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
            _ = await oracle.sendMessage("In the background", sessionID: chat.id, overrideModel: .gpt5)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let listed = try XCTUnwrap(oracle.sessions.first { $0.id == chat.id })
            XCTAssertTrue(listed.isListStub)
            XCTAssertEqual(oracle.messagesSnapshot(for: chat.id).count, 4, "The messages are still in memory")

            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let otherWindow = ChatDataService()
            var otherCopy = try await otherWindow.loadChatSession(from: XCTUnwrap(chat.fileURL), for: workspace)
            otherCopy.name = "First name"
            otherCopy.messages[1] = StoredMessage(id: chat.messages[1].id, isUser: false, rawText: "Edited answer", sequenceIndex: 1)
            _ = try await otherWindow.saveChatSession(otherCopy, for: workspace)
            let reopened = await oracle.ensureSessionLoadedForBackground(listed)
            XCTAssertEqual(reopened?.messages.map(\.rawText).prefix(2), ["Question", "Answer"], "The live messages win over the file")
            otherCopy.name = "Second name"
            _ = try await otherWindow.saveChatSession(otherCopy, for: workspace)

            _ = await oracle.sendMessage("Another one", sessionID: chat.id, overrideModel: .gpt5)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let saved = try await oracle.chatData.loadChatSession(from: XCTUnwrap(chat.fileURL))
            XCTAssertEqual(saved.name, "Second name")
            XCTAssertEqual(saved.messages.filter(\.isUser).map(\.rawText), ["Question", "In the background", "Another one"])
            XCTAssertEqual(saved.messages[1].rawText, "Edited answer")
        }

        func testRenameOrNewTabDuringTheFirstSaveOfABackgroundChatKeepsItsMessages() async throws {
            for renames in [true, false] {
                let label = renames ? "rename" : "new tab"
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "first-save")
                addTeardownBlock { await fixture.cleanup() }
                let oracle = fixture.window.oracleViewModel
                // A chat whose tab is closed gets a new one.
                let created = await oracle.startNewChatSession(
                    tabID: renames ? fixture.tabID : UUID(), activateInUI: false, setActiveForTab: false, reuseBlankSession: false
                )
                let id = try XCTUnwrap(created, label)
                // An unavailable model adds a question and its error without waiting for a provider.
                fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
                let resumeSaves = try await holdFileSaves(in: fixture)
                defer { resumeSaves.signal() }
                _ = await oracle.sendMessage("Question", sessionID: id, overrideModel: .gpt5)
                let listed = try XCTUnwrap(oracle.sessions.first { $0.id == id }, label)
                XCTAssertNil(listed.fileURL, "\(label): the first save is still waiting")

                if renames {
                    oracle.renameSession(id: id, newName: "Renamed")
                } else {
                    let tab = await oracle.ensureTabForSession(listed)
                    XCTAssertNotEqual(try XCTUnwrap(tab), listed.composeTabID)
                }
                let changed = try XCTUnwrap(oracle.sessions.first { $0.id == id }, label)
                let contents = oracle.messagesSnapshot(for: id).map(\.content)
                XCTAssertEqual(contents.count, 2, label)
                resumeSaves.signal()
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                let row = try XCTUnwrap(oracle.sessions.first { $0.id == id }, label)
                XCTAssertEqual(row.effectiveMessageCount, 2, "\(label): a chat that counts as empty can be reused for a new one")
                let saved = try await oracle.chatData.loadChatSession(from: XCTUnwrap(row.fileURL, label))
                XCTAssertEqual(saved.messages.map(\.rawText), contents, label)
                XCTAssertEqual(saved.name, changed.name, label)
                XCTAssertEqual(saved.composeTabID, changed.composeTabID, label)
            }
        }

        func testDeletingAChatDuringItsFirstSaveLeavesNoFile() async throws {
            guard #available(macOS 26, *) else { throw XCTSkip("Starting the save synchronously requires Task.immediate") }
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "delete-first-save")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let answer = StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 0)
            let chat = ChatSession(workspaceID: fixture.workspaceID, messages: [answer])
            oracle.sessions.append(chat)

            let save = Task.immediate { @MainActor in try await oracle.autosaveSession(chat) }
            await oracle.deleteSession(chat)
            let file = try await save.value
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }

        /// A second change comes after a save has written the file and before that save reports back to the chat.
        func testOverlappingSavesLeaveTheNewestStateInTheChatAndItsFile() async throws {
            for change in ["delete the question", "deselect the prompt", "rename"] {
                let deletesQuestion = change == "delete the question"
                let renames = change == "rename"
                let label = change
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "overlapping-saves")
                addTeardownBlock { await fixture.cleanup() }
                let turns = makeTurnDriver(for: fixture)
                let oracle = fixture.window.oracleViewModel
                let prompts = fixture.window.promptManager
                let chat = try await openOldChat(in: fixture)
                let file = try XCTUnwrap(chat.fileURL, label)
                let original = try Data(contentsOf: file)
                let selected = UUID()
                if deletesQuestion {
                    _ = try await turns.start("Unanswered", in: chat.id)
                }

                let resumeSaves = try await holdFileSaves(in: fixture)
                defer { resumeSaves.signal() }
                if deletesQuestion {
                    await oracle.cancelAIResponse(in: chat.id)
                } else {
                    prompts.selectedPromptIDsForChat = [selected]
                    oracle.autosaveChatHistory()
                }
                await Task { @MainActor in }.value // The save, which was started earlier, is in the queue now.
                resumeSaves.signal()
                try blockMainThread(untilContentsChangeOf: file, from: original)

                if renames {
                    oracle.renameSession(id: chat.id, newName: "Renamed")
                } else if deletesQuestion {
                    let question = try XCTUnwrap(oracle.messagesSnapshot(for: chat.id).last, label)
                    XCTAssertEqual(question.content, "Unanswered")
                    await oracle.removeMessage(question.id, from: chat.id)
                } else {
                    prompts.selectedPromptIDsForChat = []
                    oracle.autosaveChatHistory()
                }
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                let row = try XCTUnwrap(oracle.sessions.first { $0.id == chat.id }, label)
                let saved = try await oracle.chatData.loadChatSession(from: file)
                for (place, state) in [("row", row), ("file", saved)] {
                    XCTAssertEqual(state.messages.map(\.rawText), ["Question", "Answer"], "\(label): \(place)")
                    XCTAssertEqual(state.selectedPromptIDs, renames ? [selected] : [], "\(label): \(place)")
                    XCTAssertEqual(state.name, renames ? "Renamed" : chat.name, "\(label): \(place)")
                }

                // Leaving the chat saves its row, unless nothing changed since the last save.
                let settled = try Data(contentsOf: file)
                try await openBlankTab(in: fixture)
                XCTAssertEqual(try Data(contentsOf: file), settled, label)
            }
        }

        /// Until a save succeeds, only the chat in memory has the turn. The next question and the file both need it.
        func testABackgroundTurnStaysInMemoryUntilItIsSaved() async throws {
            for saveFails in [false, true] {
                let label = saveFails ? "failed save" : "waiting save"
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "unsaved-turn")
                addTeardownBlock { await fixture.cleanup() }
                let turns = makeTurnDriver(for: fixture)
                let oracle = fixture.window.oracleViewModel
                let chat = try await openOldChat(in: fixture)
                let folder = try XCTUnwrap(chat.fileURL, label).deletingLastPathComponent().path
                // The two chats shown last stay in memory anyway.
                try await openBlankTab(in: fixture)
                try await openBlankTab(in: fixture)
                XCTAssertTrue(oracle.messagesSnapshot(for: chat.id).isEmpty, label)

                let resumeSaves = try await saveFails ? nil : holdFileSaves(in: fixture)
                defer { resumeSaves?.signal() }
                if saveFails {
                    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
                }
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
                func ask(_ question: String, answer: String) async throws {
                    let call = try turns.call(question, in: chat.id, through: nil)
                    try await turns.answer(chat.id, answer)
                    _ = try await turns.outcome(of: call).get()
                }
                try await ask("In the background", answer: "Reply")
                if saveFails {
                    await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
                }
                // The end of a call unloads the chats that nothing needs.
                oracle.pinSession(chat.id)
                oracle.unpinSession(chat.id)

                try await ask("Follow-up", answer: "Later")
                let request = try XCTUnwrap(turns.submissions.messages.last, label).conversationMessages
                XCTAssertEqual(request.dropLast().map(\.content), ["Question", "Answer", "In the background", "Reply"], label)
                resumeSaves?.signal()
                let saved = try await savedMessages(of: chat.id, in: fixture)
                XCTAssertEqual(saved.map(\.rawText), ["Question", "Answer", "In the background", "Reply", "Follow-up", "Later"], label)
                XCTAssertTrue(oracle.messagesSnapshot(for: chat.id).isEmpty, "\(label): the saved chat can be unloaded")
            }
        }

        func testLeavingAChatWhoseFileIsMissingWritesItAgain() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "missing-file")
            addTeardownBlock { await fixture.cleanup() }
            let chat = try await openOldChat(in: fixture)
            try FileManager.default.removeItem(at: XCTUnwrap(chat.fileURL))

            try await openBlankTab(in: fixture)
            let saved = try await savedMessages(of: chat.id, in: fixture)
            XCTAssertEqual(saved.map(\.rawText), ["Question", "Answer"])
        }

        func testMessagesKeepTheirTimesThroughLaterSaves() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "message-times")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let chat = try await openOldChat(in: fixture)

            // An unavailable model adds a question and its error without waiting for a provider.
            fixture.window.apiSettingsViewModel.isOpenAIKeyValid = false
            let sent = Date()
            _ = await oracle.sendMessage("Next question", sessionID: chat.id, overrideModel: .gpt5)
            let extended = try await savedMessages(of: chat.id, in: fixture)
            XCTAssertEqual(extended.count, 4)
            XCTAssertEqual(extended.prefix(2).map(\.timestamp), chat.messages.map(\.timestamp))
            XCTAssertTrue(extended.dropFirst(2).allSatisfy { $0.timestamp >= sent })

            // The chat is left while only a message before the last one has unsaved text.
            oracle.updateMessage(withId: chat.messages[1].id) { $0.updateContent("Edited answer") }
            try await openBlankTab(in: fixture)
            let edited = try await savedMessages(of: chat.id, in: fixture)
            XCTAssertEqual(edited.map(\.rawText), ["Question", "Edited answer"] + extended.dropFirst(2).map(\.rawText))
            XCTAssertEqual(edited.map(\.timestamp), extended.map(\.timestamp))
        }

        func testForkIsSavedWithTheTimesOfItsCopiedMessages() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "fork-times")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let chat = try await openOldChat(in: fixture)
            await oracle.forkChatSession(from: chat.messages[1].id, in: chat.id)
            let fork = try XCTUnwrap(oracle.currentSessionID)
            XCTAssertNotEqual(fork, chat.id)

            try await openBlankTab(in: fixture)
            let saved = try await savedMessages(of: fork, in: fixture)
            XCTAssertEqual(saved.map(\.rawText), ["Question", "Answer"])
            XCTAssertEqual(saved.map(\.timestamp), chat.messages.map(\.timestamp))
        }

        func testQueuedSaveUsesCurrentWorkspaceStorage() async throws {
            guard #available(macOS 26, *) else { throw XCTSkip("Starting the save synchronously requires Task.immediate") }
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "queued-save")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let manager = fixture.window.workspaceManager
            let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            let chat = ChatSession(workspaceID: fixture.workspaceID, name: "Queued answer")
            let custom = fixture.storageRoot.appendingPathComponent("Custom", isDirectory: true)

            let save = ChatDataService.test_withFileSavesPaused {
                let task = Task.immediate { @MainActor in try await oracle.autosaveSession(chat) }
                manager.workspaces[index].customStoragePath = custom
                return task
            }
            let url = try await save.value
            XCTAssertEqual(url.deletingLastPathComponent(), custom.appendingPathComponent("Chats", isDirectory: true))
            let saved = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(saved.id, chat.id)
        }

        func testDeleteRequiresTheSelectedChat() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "selected-chat")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            var chat = ChatSession(workspaceID: fixture.workspaceID, name: "Saved answer")
            let url = try await oracle.autosaveSession(chat)
            let original = try Data(contentsOf: url)
            var other = ChatSession(workspaceID: fixture.workspaceID)
            other.fileURL = url
            await oracle.deleteSession(other)
            XCTAssertEqual(try Data(contentsOf: url), original)

            chat.fileURL = url
            await oracle.deleteSession(chat)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }

        func testStubRenameRequiresItsOwnReadableTranscript() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "stub-rename")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let answer = StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 0)
            let chat = ChatSession(workspaceID: fixture.workspaceID, messages: [answer])
            let url = try await oracle.autosaveSession(chat)
            var stub = chat.listStub()
            stub.name = "Edited"
            let other = ChatSession(workspaceID: fixture.workspaceID, name: "Other", messages: [answer])
            let otherURL = try await oracle.autosaveSession(other)
            let original = try Data(contentsOf: otherURL)
            for source in [nil, otherURL] {
                stub.fileURL = source
                do {
                    _ = try await oracle.autosaveSession(stub)
                    XCTFail("A stub without its source must not save")
                } catch {}
            }
            XCTAssertEqual(try Data(contentsOf: otherURL), original)
            stub.fileURL = url
            _ = try await oracle.autosaveSession(stub)
            let saved = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(saved.name, "Edited")
            XCTAssertEqual(saved.messages.map(\.id), [answer.id])
            XCTAssertEqual(saved.shortID, chat.shortID)
        }

        func testOrdinarySendCannotRenameAGroupWhileChoosingAChat() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-name")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let unused = try await oracle.runOracleGroup(membership: group, turnID: UUID()) { _, _ in throw CancellationError() }
            _ = await oracle.settleOracleGroup(unused)
            let primary = group.members[0].chatID
            for requested in [nil, primary.uuidString] {
                do {
                    _ = try await oracle.locateOrCreateChat(requested, desiredName: "Replacement")
                    XCTFail("Expected a refusal")
                } catch let error as ChatToolError {
                    XCTAssertTrue(error.message.contains("still answering"))
                }
                XCTAssertEqual(oracle.sessions.first { $0.id == primary }?.name, "Plan")
            }
        }

        func testGroupChecksAllChatsBeforeContinuingAndRefreshesCleanCopies() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-reload")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let ids = group.members.map(\.chatID)
            let first = turns.run(group)
            for id in ids {
                try await turns.answer(id, "Old")
            }
            _ = try await oracle.settleOracleGroup(first.value)
            let urls = try ids.map { id in try XCTUnwrap(oracle.sessions.first { $0.id == id }?.fileURL) }
            var secondary = try await turns.readChat(ids[1])
            let original = try Data(contentsOf: urls[1])
            await oracle.switchToSession(fixture.sessionID)
            oracle.storeDraftText(for: fixture.sessionID, "Draft")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)

            func checkRefusal(_ reason: ChatToolError = OracleViewModel.oracleGroupUnavailable) async throws {
                let before = urls.map { try? Data(contentsOf: $0) }
                let messages = ids.map { oracle.messagesSnapshot(for: $0).map(\.content) }
                let call = try turns.call("Again", in: ids[1], through: MCPWindowToolName.oracleSend)
                let result = try await turns.outcome(of: call)
                XCTAssertThrowsError(try result.get()) { XCTAssertEqual(($0 as? ChatToolError)?.message, reason.message) }
                XCTAssertEqual(ids.map { oracle.messagesSnapshot(for: $0).map(\.content) }, messages)
                XCTAssertEqual(urls.map { try? Data(contentsOf: $0) }, before)
                XCTAssertEqual(oracle.currentSessionID, fixture.sessionID)
                XCTAssertEqual(oracle.retrieveDraftText(for: fixture.sessionID), "Draft")
                XCTAssertEqual(turns.submissions.messages.count, 2)
                XCTAssertFalse(OracleViewModel.runningOracleGroupIDs.contains(group.groupID))
                XCTAssertFalse(ids.contains { oracle.isSessionPinnedForTesting($0) })
            }

            try FileManager.default.removeItem(at: urls[1])
            try await checkRefusal()
            var malformed = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            malformed["messages"] = [["id": UUID().uuidString]]
            try JSONSerialization.data(withJSONObject: malformed).write(to: urls[1])
            _ = try await oracle.chatData.loadChatSessionStub(from: urls[1])
            try await checkRefusal()
            let changes: [(inout ChatSession) -> Void] = [
                { $0.oracleGroup = .init(groupID: group.groupID, members: group.members.reversed()) },
                { $0.oracleGroup = nil }, { $0.workspaceID = UUID() }, { $0.composeTabID = UUID() },
                { $0.agentModeRunID = UUID() }, { $0.agentModeSessionID = UUID() }
            ]
            for change in changes {
                var changed = secondary
                change(&changed)
                try JSONEncoder().encode(changed).write(to: urls[1])
                try await checkRefusal()
            }

            try original.write(to: urls[1])
            for id in ids {
                await oracle.ensureSessionMessagesLoaded(id)
            }
            let message = try XCTUnwrap(oracle.messagesSnapshot(for: ids[0]).last)
            oracle.updateMessage(withId: message.id) { $0.updateContent("Local") }
            secondary.messages[1] = StoredMessage(isUser: false, rawText: "New", sequenceIndex: 1)
            try JSONEncoder().encode(secondary).write(to: urls[1])

            turns.rejectSubmissions()
            let observer = oracle.oracleTurnObserverForTesting
            let sibling = try fixture.copyToEarlierFolder(urls[1])
            let untouched = try Data(contentsOf: sibling)
            for (lane, replacement) in [(0, nil), (1, Optional(sibling))] {
                let index = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == ids[lane] })
                oracle.setOracleTurnObserverForTesting { [weak oracle] id, checkpoint in
                    if case .groupMemberLoaded = checkpoint, id == ids[1 - lane] {
                        oracle?.sessions[index].fileURL = replacement
                    }
                }
                try await checkRefusal()
                XCTAssertEqual(oracle.sessions[index].fileURL, replacement)
                XCTAssertEqual(try Data(contentsOf: sibling), untouched)
                oracle.sessions[index].fileURL = urls[lane]
            }

            let index = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == ids[0] })
            let primary = oracle.sessions[index]
            oracle.setOracleTurnObserverForTesting { [weak oracle] id, checkpoint in
                if case .groupMemberLoaded = checkpoint, id == primary.id {
                    oracle?.sessions.remove(at: index)
                }
            }
            try await checkRefusal()
            guard !oracle.sessions.contains(where: { $0.id == primary.id }) else {
                return XCTFail("The follow-up restored the removed primary")
            }
            oracle.sessions.insert(primary, at: index)
            oracle.setOracleTurnObserverForTesting(observer)
            try await oracle.prepareOracleGroup(group, tabContext: nil, activateInUI: true)
            XCTAssertEqual(ids.map { oracle.messagesSnapshot(for: $0).last?.content }, ["Local", "New"])
            oracle.releaseOracleGroup(group)

            oracle.sessions.removeAll { $0.id == ids[1] }
            try await oracle.prepareOracleGroup(group, tabContext: nil, activateInUI: true)
            XCTAssertEqual(oracle.sessions.first { $0.id == ids[1] }?.messages.last?.rawText, "New")
            oracle.releaseOracleGroup(group)

            _ = await oracle.sendMessage("Busy", sessionID: ids[0], overrideModel: fixture.model)
            _ = try await turns.packaged(ids[0])
            try await checkRefusal(OracleViewModel.oracleGroupBusy)
            await oracle.cancelStreaming(in: ids[0])
        }

        func testBackgroundGroupContinuesAfterItsTabGainsAndLosesFocusDuringLookup() async throws {
            guard #available(macOS 26, *) else { throw XCTSkip("Starting the read synchronously requires Task.immediate") }
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-background")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let prompts = fixture.window.promptManager
            let server = fixture.window.mcpServer
            let turns = makeTurnDriver(for: fixture)
            let group = await turns.savedGroup()
            let ids = group.members.map(\.chatID)
            let other = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Other")
            let otherID = try XCTUnwrap(other).id
            await prompts.switchComposeTab(otherID)
            let displayed = oracle.currentSessionID
            let background = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            oracle.sessions.removeAll { ids.contains($0.id) }

            server.setOracleChatSendOverrideForTesting { args, promptVM, context, policy in
                let send = Task.immediate { @MainActor in
                    try await oracle.tool_oracleSend(args: args, promptVM: promptVM, completionPolicy: policy, tabContext: context)
                }
                var focused = background
                focused.activeComposeTabID = fixture.tabID
                prompts.loadComposeTabsFromWorkspace(focused)
                return try await send.value
            }
            defer { server.setOracleChatSendOverrideForTesting(nil) }
            let observe = oracle.oracleTurnObserverForTesting
            oracle.setOracleTurnObserverForTesting { id, checkpoint in
                if case .groupMemberLoaded = checkpoint, id == ids[0] {
                    XCTAssertEqual(prompts.activeComposeTabID, fixture.tabID)
                    prompts.loadComposeTabsFromWorkspace(background)
                }
                await observe?(id, checkpoint)
            }
            let call = turns.call(["message": .string("Again"), "chat_id": .string(ids[1].uuidString)])
            for id in ids {
                try await turns.answer(id, "Answer")
            }
            let reply = try await turns.outcome(of: call).get()
            XCTAssertEqual(reply.decode(OracleGroupResult.self)?.oracleResults.map(\.response), ["Answer", "Answer"])
            XCTAssertEqual(prompts.activeComposeTabID, otherID)
            XCTAssertEqual(oracle.currentSessionID, displayed)
        }

        func testDeletingALaneDuringPreparationRefusesTheFollowUp() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-delete-during-load")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.savedGroup()
            let ids = group.members.map(\.chatID)
            await oracle.switchToSession(ids[1])
            let primary = try await turns.readChat(ids[0])
            let url = try XCTUnwrap(primary.fileURL)
            oracle.setOracleTurnObserverForTesting { [weak oracle] id, checkpoint in
                if case .groupMemberLoaded = checkpoint, id == primary.id {
                    await oracle?.deleteSession(primary)
                }
            }

            let call = try turns.call("Again", in: ids[1], through: MCPWindowToolName.oracleSend)
            let result = try await turns.outcome(of: call)
            XCTAssertThrowsError(try result.get()) {
                XCTAssertEqual(($0 as? ChatToolError)?.message, OracleViewModel.oracleGroupUnavailable.message)
            }
            XCTAssertTrue(turns.submissions.messages.isEmpty)
            XCTAssertFalse(OracleViewModel.runningOracleGroupIDs.contains(group.groupID))
            XCTAssertFalse(ids.contains { oracle.isSessionPinnedForTesting($0) })
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            XCTAssertFalse(oracle.sessions.contains { $0.id == primary.id })
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }

        func testOracleSendKeepsTheDraftAndContinuesTheOriginalRoster() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-routes")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            oracle.storeDraftText(for: fixture.sessionID, "Draft")
            let second = AIModel.openaiCustom(name: "other").rawValue
            fixture.configureRoster([second])
            let first = turns.call(["message": .string("First")])
            let group = try await turns.startedGroup()
            let ids = group.members.map(\.chatID)
            XCTAssertEqual(group.members.map(\.modelRaw), [fixture.model.rawValue, second])
            XCTAssertFalse(ids.contains(fixture.sessionID))
            XCTAssertEqual(oracle.retrieveDraftText(for: fixture.sessionID), "Draft")
            fixture.configureRoster([])

            let manager = fixture.window.workspaceManager
            func finish(_ call: Task<Value, Error>, step: Int) async throws {
                try await turns.answer(ids[1], "Fast \(step)")
                try await turns.answer(ids[0], "Slow \(step)")
                let reply = try await turns.outcome(of: call).get()
                let result = try XCTUnwrap(reply.decode(OracleGroupResult.self))
                XCTAssertEqual(reply.objectValue?["mode"]?.stringValue, "chat")
                XCTAssertEqual(result.groupID, group.groupID)
                XCTAssertEqual(result.oracleResults.map(\.modelID), [fixture.model.rawValue, second])
                XCTAssertEqual(result.oracleResults.map(\.response), ["Slow \(step)", "Fast \(step)"])
                XCTAssertEqual(oracle.currentSessionID, ids[0])
            }
            try await finish(first, step: 1)

            await oracle.switchToSession(fixture.sessionID)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let files = try ids.map { id in try XCTUnwrap(oracle.sessions.first { $0.id == id }?.fileURL) }
            let original = try Data(contentsOf: files[1])
            let sibling = try fixture.copyToEarlierFolder(files[1])
            oracle.sessions.removeAll { ids.contains($0.id) }

            let explicit: [String: Value] = ["message": .string("Explicit"), "chat_id": .string(ids[1].uuidString)]
            let observer = oracle.oracleTurnObserverForTesting
            turns.rejectSubmissions()
            oracle.setOracleTurnObserverForTesting(nil)
            let changed = oracle.$currentSessionID.first { $0 == ids[0] }.sink { _ in
                manager.setActiveChatSessionID(fixture.sessionID, forTabID: fixture.tabID)
            }
            let result = try await turns.outcome(of: turns.call(explicit))
            changed.cancel()
            XCTAssertThrowsError(try result.get()) {
                XCTAssertEqual(($0 as? ChatToolError)?.message, OracleViewModel.oracleGroupUnavailable.message)
            }
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), fixture.sessionID)
            XCTAssertEqual(oracle.currentSessionID, ids[0])
            XCTAssertFalse(ids.contains { oracle.isSessionPinnedForTesting($0) })
            XCTAssertFalse(OracleViewModel.runningOracleGroupIDs.contains(group.groupID))
            XCTAssertEqual(turns.submissions.messages.count, 2)
            oracle.setOracleTurnObserverForTesting(observer)

            try await finish(turns.call(explicit), step: 2)
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), ids[0])
            manager.setActiveChatSessionID(nil, forTabID: fixture.tabID)
            try await finish(turns.call(["message": .string("Implicit"), "chat_id": .null, "mode": .null, "model": .null]), step: 3)
            XCTAssertEqual(try Data(contentsOf: files[1]), original)
            for (index, file) in [files[0], sibling].enumerated() {
                let saved = try await oracle.chatData.loadChatSession(from: file)
                let answer = index == 0 ? "Slow" : "Fast"
                XCTAssertEqual(saved.messages.map(\.rawText), ["First", "\(answer) 1", "Explicit", "\(answer) 2", "Implicit", "\(answer) 3"])
            }
            XCTAssertEqual(oracle.retrieveDraftText(for: fixture.sessionID), "Draft")
            let override = turns.call(["message": .string("Change"), "model": .string("current_chat_model")])
            let refusal = try await turns.outcome(of: override)
            XCTAssertThrowsError(try refusal.get()) { XCTAssertTrue("\($0)".contains("Omit model")) }
        }

        func testUnavailableOracleKeepsItsChatAndTheOtherAnswerOnEachTurn() async throws {
            for failed in [0, 1] {
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-failure-\(failed)")
                addTeardownBlock { await fixture.cleanup() }
                let turns = makeTurnDriver(for: fixture)
                let available = fixture.model.rawValue
                let unavailable = AIModel.anthropicCustom(name: "missing").rawValue
                fixture.configureRoster(failed == 0 ? [available] : ["codex_cli_unknown"], primary: failed == 0 ? unavailable : available)
                let first = turns.call(["message": .string("Question"), "new_chat": .bool(true)])
                let group = try await turns.startedGroup()
                let ids = group.members.map(\.chatID)
                for step in 1 ... 2 {
                    let call = step == 1 ? first : try turns.call("Again", in: ids[failed], through: MCPWindowToolName.oracleSend)
                    try await turns.answer(ids[1 - failed], "Answer \(step)")
                    let reply = try await turns.outcome(of: call).get()
                    let result = try XCTUnwrap(reply.decode(OracleGroupResult.self))
                    XCTAssertEqual(result.status, failed == 0 ? .failed : .partialFailure)
                    XCTAssertEqual(reply.objectValue?["response"]?.stringValue, failed == 0 ? nil : "Answer \(step)")
                    XCTAssertEqual(result.oracleResults[failed].error?.code, .modelUnavailable)
                    XCTAssertEqual(result.oracleResults[1 - failed].response, "Answer \(step)")
                    for (index, id) in ids.enumerated() {
                        let saved = try await turns.readChat(id)
                        XCTAssertEqual(saved.messages.count, 2 * step)
                        XCTAssertEqual(result.oracleResults[index].chatID, saved.shortID)
                        XCTAssertEqual(saved.oracleLaneOutcome?.status, index == failed ? .failed : .completed)
                        XCTAssertEqual(saved.oracleLaneOutcome?.answerMessageID, saved.messages.last?.id)
                    }
                }
            }
        }

        func testClosingTheWindowWaitsForTheLastOracleSave() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "window-close")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let answer = StoredMessage(isUser: false, rawText: "Finished answer", sequenceIndex: 0)
            let chat = ChatSession(workspaceID: fixture.workspaceID, messages: [answer])
            oracle.refreshOracleChat(chat)
            oracle.currentSessionID = chat.id

            let resume = try await holdFileSaves(in: fixture)
            oracle.autosaveChatHistory(for: chat.id, force: true)
            let release = Task { @MainActor in
                _ = await MCPWindowTestSupport.waitUntil { oracle.isStoppingForTermination || Task.isCancelled }
                resume.signal()
            }
            await fixture.window.tearDown()
            release.cancel()
            let file = try XCTUnwrap(
                oracle.sessions.first { $0.id == chat.id }?.fileURL,
                "The window finished closing before the reply was saved"
            )
            let saved = try await oracle.chatData.loadChatSession(from: file)
            XCTAssertEqual(saved.messages.last?.rawText, "Finished answer")
        }

        func testQuitKeepsTheQuestionAndThePartThatHadArrived() async throws {
            for part in ["Half an answer", nil] {
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "quit")
                addTeardownBlock { await fixture.cleanup() }
                let oracle = fixture.window.oracleViewModel
                let turns = makeTurnDriver(for: fixture)
                let turn = try await turns.start("Question", in: fixture.sessionID)
                if let part {
                    try await turns.answer(fixture.sessionID, part, terminal: nil)
                } else {
                    try await turns.submit(turn, to: fixture.stream)
                }

                await WindowStatesManager.shared.shutdownAllAgentSessions()
                let saved = try await turns.readChat(fixture.sessionID)
                XCTAssertEqual(saved.messages.map(\.rawText), ["Question", part].compactMap(\.self))
                let late = await oracle.sendMessage("Late", sessionID: fixture.sessionID)
                XCTAssertNil(late)
            }
        }

        func testQuitWaitsUntilEveryOracleOfAGroupHasSavedItsPart() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-quit")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.configureRoster(Array(repeating: fixture.model.rawValue, count: 2))
            _ = turns.call(["message": .string("Question")])
            let group = try await turns.startedGroup()
            for (index, member) in group.members.enumerated() {
                try await turns.answer(member.chatID, "Part \(index)", terminal: nil)
            }

            await WindowStatesManager.shared.shutdownAllAgentSessions()
            XCTAssertEqual(group.members.count, 3)
            for (index, member) in group.members.enumerated() {
                let saved = try await turns.readChat(member.chatID)
                XCTAssertEqual(saved.messages.map(\.rawText), ["Question", "Part \(index)"])
                XCTAssertEqual(saved.oracleLaneOutcome?.status, .cancelled)
            }
        }

        func testLostClientLeavesAllOraclesRunningUntilTheySaveAndCanContinue() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-disconnect")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.configureRoster([fixture.model.rawValue])
            let call = turns.call(["message": .string("Question")])
            let group = try await turns.startedGroup()
            let ids = group.members.map(\.chatID)
            for id in ids {
                _ = try await turns.packaged(id)
            }
            call.cancel()
            try await assertToolCancelled(turns.outcome(of: call), "lost client")
            let early = try turns.call("Early", in: ids[1], through: MCPWindowToolName.oracleSend)
            let refused = try await turns.outcome(of: early)
            XCTAssertThrowsError(try refused.get()) { XCTAssertTrue("\($0)".contains("still answering")) }
            for id in ids {
                try await turns.answer(id, "Complete")
            }
            try await turns.wait(until: "The group saved") { !OracleViewModel.runningOracleGroupIDs.contains(group.groupID) }
            for id in ids {
                let chat = try await turns.readChat(id)
                XCTAssertEqual(chat.messages.map(\.rawText), ["Question", "Complete"])
                XCTAssertEqual(chat.oracleLaneOutcome?.status, .completed)
            }
            let followUp = turns.call(["message": .string("Again")])
            for id in ids {
                try await turns.answer(id, "Second")
            }
            let result = try await turns.outcome(of: followUp).get()
            XCTAssertEqual(result.decode(OracleGroupResult.self)?.oracleResults.map(\.response), ["Second", "Second"])
        }

        func testOrdinaryAndPresetChatsStaySingleWithAnAdditionalOracle() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "single-routes")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.configureRoster([fixture.model.rawValue])
            let explicit = try turns.call("Single", in: fixture.sessionID, through: MCPWindowToolName.oracleSend)
            try await turns.answer(fixture.sessionID, "First")
            let first = try await turns.outcome(of: explicit).get()
            XCTAssertNil(first.objectValue?["oracle_count"])
            let implicit = turns.call(["message": .string("Continue"), "chat_id": .null, "mode": .null, "model": .null])
            try await turns.answer(fixture.sessionID, "Second")
            let second = try await turns.outcome(of: implicit).get()
            XCTAssertEqual(second.objectValue?["mode"]?.stringValue, "chat")
            XCTAssertEqual(second.objectValue?["chat_id"], first.objectValue?["chat_id"])

            let manager = ModelPresetsManager.shared
            let previous = manager.presets
            defer { manager.presets = previous }
            manager.presets = [ModelPreset(name: "Single", model: fixture.model)]
            GlobalSettingsStore.shared.setMCPShowModelPresets(true, commit: false)
            let preset = turns.call(["message": .string("Preset"), "new_chat": .bool(true)])
            let oracle = fixture.window.oracleViewModel
            try await turns.wait(until: "The preset started") { oracle.currentSessionID != fixture.sessionID }
            try await turns.answer(XCTUnwrap(oracle.currentSessionID), "Only")
            let reply = try await turns.outcome(of: preset).get()
            XCTAssertEqual(reply.objectValue?["response"]?.stringValue, "Only")
            XCTAssertNil(reply.objectValue?["oracle_count"])
        }

        func testAdditionalOraclesChooseAndKeepConfiguredLanes() async throws {
            for tool in [MCPWindowToolName.oracleSend, MCPWindowToolName.askOracle] {
                let (fixture, turns) = try await makeAnsweringOracles(for: tool)
                let first = AIModel.openaiCustom(name: "first").rawValue
                let last = AIModel.openaiCustom(name: "last").rawValue
                fixture.configureRoster([first, "missing", first, last])

                var args: [String: Value] = ["message": .string("Ask"), "new_chat": .bool(true), "additional_oracles": .array([])]
                let outcome = try await turns.outcome(of: turns.call(args, through: tool))
                guard case let .success(single) = outcome else {
                    XCTFail("\(tool): \(outcome)")
                    continue
                }
                XCTAssertEqual(single.objectValue?["response"]?.stringValue, "Answer")
                XCTAssertNil(single.objectValue?["oracle_count"])
                XCTAssertEqual(turns.submissions.messages.count, 1)

                args["additional_oracles"] = .array([.string(last), .string(first)])
                let expected = [fixture.model.rawValue, first, first, last]
                for step in 1 ... 2 {
                    let reply = try await turns.outcome(of: turns.call(args, through: tool)).get()
                    let result = try XCTUnwrap(reply.decode(OracleGroupResult.self))
                    XCTAssertEqual(result.oracleResults.map(\.modelID), expected)
                    XCTAssertEqual(turns.submissions.messages.count, 1 + step * expected.count)
                    fixture.configureRoster([])
                    args = try ["message": .string("Again"), "chat_id": .string(XCTUnwrap(result.oracleResults.last?.chatID))]
                }

                args["additional_oracles"] = .null
                let continued = try await turns.outcome(of: turns.call(args, through: tool))
                XCTAssertEqual(try continued.get().decode(OracleGroupResult.self)?.oracleResults.map(\.modelID), expected)

                fixture.configureRoster([first, last])
                let call = turns.call(["message": .string("All"), "new_chat": .bool(true), "additional_oracles": .null], through: tool)
                let all = try await turns.outcome(of: call)
                XCTAssertEqual(try all.get().decode(OracleGroupResult.self)?.oracleResults.map(\.modelID), [fixture.model.rawValue, first, last])
            }
        }

        func testSwitchedOffOraclesLeaveNewConversationsToThePrimaryAndKeepGroups() async throws {
            for tool in [MCPWindowToolName.oracleSend, MCPWindowToolName.askOracle] {
                let (fixture, turns) = try await makeAnsweringOracles(for: tool)
                let extra = AIModel.openaiCustom(name: "extra").rawValue
                // Not the window's own Oracle model, which answers only if the profile has no list.
                let primary = AIModel.openaiCustom(name: "primary").rawValue
                XCTAssertNotEqual(fixture.window.promptManager.planningModelName, primary)
                fixture.configureRoster([extra], primary: primary)
                let started = try await turns.outcome(of: turns.call(["message": .string("Ask"), "new_chat": .bool(true)], through: tool)).get()
                let group = try XCTUnwrap(started.decode(OracleGroupResult.self), tool)

                fixture.configureRoster([extra], primary: primary, enabled: false)
                let followUp = turns.call(["message": .string("Again"), "chat_id": .string(group.primary.chatID)], through: tool)
                let continued = try await turns.outcome(of: followUp).get()
                XCTAssertEqual(continued.decode(OracleGroupResult.self)?.oracleResults.map(\.modelID), [primary, extra], tool)

                for choice in [Value.null, .array([])] {
                    turns.submissions.models.removeAll()
                    let args: [String: Value] = ["message": .string("New"), "new_chat": .bool(true), "additional_oracles": choice]
                    let single = try await turns.outcome(of: turns.call(args, through: tool)).get()
                    XCTAssertEqual(single.objectValue?["response"]?.stringValue, "Answer", tool)
                    XCTAssertNil(single.objectValue?["oracle_count"], tool)
                    XCTAssertEqual(turns.submissions.models, [primary], tool)
                }

                let named: [String: Value] = ["message": .string("Named"), "new_chat": .bool(true), "additional_oracles": .array([.string(extra)])]
                let refused = try await turns.outcome(of: turns.call(named, through: tool))
                XCTAssertThrowsError(try refused.get()) { XCTAssertTrue("\($0)".contains("switched off in Settings"), "\($0)") }
                XCTAssertEqual(turns.submissions.models, [primary], "\(tool): the refused call sent nothing")
            }
        }

        func testAdditionalOraclesErrorsListSelectableIDsAndCountsBeforeSending() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "oracle-ids")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.window.oracleViewModel.setOracleTurnObserverForTesting(nil)
            let id = fixture.model.rawValue
            fixture.configureRoster([id, "other", id])
            for ids in [["unknown"], [id, id]] {
                let call = turns.call(["message": .string("Ask"), "additional_oracles": .array(ids.map(Value.string))])
                let result = try await turns.outcome(of: call)
                XCTAssertThrowsError(try result.get()) {
                    XCTAssertTrue("\($0)".contains("\(id) (2), other (1)"), "\($0)")
                    XCTAssertTrue("\($0)".contains(ids.count == 1 ? "Unknown" : "Repeated"))
                }
            }
            XCTAssertTrue(turns.submissions.messages.isEmpty)
        }

        func testAdditionalOraclesRejectMalformedListsBeforeSending() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "oracle-array")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.window.oracleViewModel.setOracleTurnObserverForTesting(nil)
            let fiveIDs = ["a", "b", "c", "d", "e"].map(Value.string)
            for value: Value in [.string("one"), .array([.int(1)]), .array(fiveIDs)] {
                let call = turns.call(["message": .string("Ask"), "additional_oracles": value])
                let result = try await turns.outcome(of: call)
                XCTAssertThrowsError(try result.get()) { XCTAssertTrue("\($0)".contains("array of model IDs"), "\($0)") }
            }
            XCTAssertTrue(turns.submissions.messages.isEmpty)
        }

        func testAdditionalOraclesCannotChangeSingleOrGroupContinuations() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "oracle-follow-up")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.answerWith("First")
            _ = try await turns.outcome(of: turns.call(["message": .string("Start")])).get()
            turns.rejectSubmissions()
            for grouped in [false, true] {
                let id = grouped ? await turns.newGroup().members[1].chatID : fixture.sessionID
                for explicit in [false, true] {
                    var args: [String: Value] = ["message": .string("Again"), "additional_oracles": .array([])]
                    if explicit {
                        args["chat_id"] = .string(id.uuidString)
                    }
                    let result = try await turns.outcome(of: turns.call(args))
                    XCTAssertThrowsError(try result.get()) { XCTAssertTrue("\($0)".contains("new conversation"), "\($0)") }
                }
            }
            XCTAssertTrue(turns.submissions.messages.isEmpty)
        }

        func testAdditionalOraclesRefusalKeepsTheConnectionOnItsTab() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "oracle-binding")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let other = await fixture.window.promptManager.createBackgroundComposeTab(strategy: .blank, name: "Other")
            let chat = try await fixture.window.oracleViewModel.createSession(named: "Other", tabID: XCTUnwrap(other).id, activateInUI: false)
            for newChat in [false, true] {
                let call = turns.call([
                    "message": .string("Again"), "chat_id": .string(chat.shortID), "new_chat": .bool(newChat),
                    "additional_oracles": .array(newChat ? [.string("unknown")] : [])
                ])
                let result = try await turns.outcome(of: call)
                XCTAssertThrowsError(try result.get()) {
                    XCTAssertTrue("\($0)".contains("Use additional_oracles only for a new conversation. Omit chat_id."), "\($0)")
                }
                XCTAssertEqual(fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID]?.tabID, fixture.tabID)
            }
        }

        func testAdditionalOraclesRefusedWhenAPresetChoosesTheModel() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "oracle-preset")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.window.oracleViewModel.setOracleTurnObserverForTesting(nil)
            fixture.configureRoster([fixture.model.rawValue])
            let manager = ModelPresetsManager.shared
            let previous = manager.presets
            defer { manager.presets = previous }
            manager.presets = [ModelPreset(name: "Single", model: fixture.model)]
            GlobalSettingsStore.shared.setMCPShowModelPresets(true, commit: false)
            let list = turns.call(["op": .string("models")], through: MCPWindowToolName.oracleUtils)
            let models = try await turns.outcome(of: list).get()
            XCTAssertTrue(models.stringValue?.contains(manager.presets[0].id.uuidString) == true)
            XCTAssertTrue(models.stringValue?.contains("unavailable with Model Presets") == true)
            let call = turns.call(["message": .string("Ask"), "additional_oracles": .array([.string(fixture.model.rawValue)])])
            let result = try await turns.outcome(of: call)
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue("\($0)".contains("Model Preset"), "\($0)") }
            XCTAssertTrue(turns.submissions.messages.isEmpty)

            // Turning presets off wouldn't bring them back.
            fixture.configureRoster([fixture.model.rawValue], enabled: false)
            let off = try await turns.outcome(of: turns.call(["op": .string("models")], through: MCPWindowToolName.oracleUtils)).get()
            XCTAssertTrue(off.stringValue?.contains("Additional Oracles (switched off in Settings):") == true, "\(off)")
        }

        func testAdditionalOraclesListedWithAvailabilityBesideModelChoices() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "oracle-models")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let id = fixture.model.rawValue
            fixture.configureRoster([id, "codex_cli_unknown", id])
            let call = turns.call(["op": .string("models")], through: MCPWindowToolName.oracleUtils)
            let reply = try await turns.outcome(of: call).get()
            let models = try XCTUnwrap(reply.stringValue)
            XCTAssertTrue(models.contains("current_chat_model"))
            XCTAssertTrue(models.contains("\(id) (2): available"), models)
            XCTAssertTrue(models.contains("codex_cli_unknown (1): unavailable"), models)

            fixture.configureRoster([id], enabled: false)
            let off = try await turns.outcome(of: turns.call(["op": .string("models")], through: MCPWindowToolName.oracleUtils)).get()
            XCTAssertTrue(off.stringValue?.contains("Additional Oracles (switched off in Settings):\n- \(id) (1): unavailable") == true, "\(off)")

            fixture.configureRoster([id], primary: "")
            let blank = turns.call(["op": .string("models")], through: MCPWindowToolName.oracleUtils)
            let unconfigured = try await turns.outcome(of: blank).get()
            XCTAssertTrue(unconfigured.stringValue?.contains("primary is not configured") == true)
            XCTAssertTrue(unconfigured.stringValue?.contains("\(id) (1): unavailable") == true)

            let missing = AIModel.anthropicCustom(name: "missing").rawValue
            fixture.configureRoster([id], primary: missing)
            fixture.window.promptManager.planningModelName = missing
            let list = turns.call(["op": .string("models")], through: MCPWindowToolName.oracleUtils)
            let partial = try await turns.outcome(of: list).get()
            XCTAssertTrue(partial.stringValue?.contains("\(id) (1): available") == true)
        }

        func testNewOracleGroupRefusesAnInvalidRosterBeforeCreatingChats() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-invalid")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let before = oracle.sessions.map(\.id)
            let model = fixture.model.rawValue
            let invalid: [(Int, String, Value?)] = [(1, "", nil), (5, model, nil), (1, model, .int(3))]
            for (count, primary, chatID) in invalid {
                fixture.configureRoster(Array(repeating: model, count: count), primary: primary)
                var args: [String: Value] = ["message": .string("Question"), "new_chat": .bool(true)]
                args["chat_id"] = chatID
                let call = turns.call(args)
                let result = try await turns.outcome(of: call)
                XCTAssertThrowsError(try result.get())
                XCTAssertEqual(oracle.sessions.map(\.id), before)
            }
        }

        func testStopDuringChatCreationReleasesTheGroupBeforeSending() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "stop-creating")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.configureRoster([fixture.model.rawValue])
            let oracle = fixture.window.oracleViewModel
            let stop = oracle.$sessions.first { $0.contains { $0.oracleGroup != nil } }
                .sink { _ in fixture.window.mcpServer.cancelActiveTool() }
            defer { stop.cancel() }
            let call = turns.call(["message": .string("Stop"), "new_chat": .bool(true)])
            let group = try await turns.startedGroup()
            try await assertToolCancelled(turns.outcome(of: call), "before sending")
            try await turns.wait(until: "The stopped group was released") { !OracleViewModel.runningOracleGroupIDs.contains(group.groupID) }
            for member in group.members {
                XCTAssertFalse(oracle.isSessionPinnedForTesting(member.chatID))
                XCTAssertTrue(oracle.messagesSnapshot(for: member.chatID).isEmpty)
            }
        }

        func testStopEndsBothOraclesAndReleasesTheChats() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-stop")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            fixture.configureRoster([fixture.model.rawValue])
            await startAgentRun(fixture.runID, in: fixture)
            let call = turns.call(["message": .string("Stop"), "new_chat": .bool(true)], through: MCPWindowToolName.askOracle)
            let group = try await turns.startedGroup()
            for member in group.members {
                try await turns.answer(member.chatID, "Partial", terminal: nil)
            }
            fixture.window.mcpServer.cancelActiveTool()
            try await assertToolCancelled(turns.outcome(of: call), "user stop")
            try await turns.wait(until: "Both lanes stopped") { !OracleViewModel.runningOracleGroupIDs.contains(group.groupID) }
            for member in group.members {
                XCTAssertFalse(fixture.window.oracleViewModel.isSessionPinnedForTesting(member.chatID))
                XCTAssertNil(fixture.window.oracleViewModel.activeQueryId(for: member.chatID))
                let saved = try await turns.readChat(member.chatID)
                XCTAssertEqual(saved.oracleLaneOutcome?.status, .cancelled)
                XCTAssertEqual(saved.messages.last?.rawText, "Partial")
            }
        }

        func testGroupStopWaitsForLateQueriesAndSavesPartialText() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-stop")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let turns = makeTurnDriver(for: fixture)
            let group = await turns.newGroup(3)
            let ids = group.members.map(\.chatID)
            let registration = OracleTurnGate()
            defer { registration.open() }
            let call = turns.run(group, lateRegistration: registration)
            try await turns.answer(ids[0], "Done")
            let writing = try await turns.answer(ids[1], "Partial", terminal: nil)
            let late = try await turns.answer(ids[2], "Late", terminal: nil)
            XCTAssertTrue(registration.isHolding)

            call.cancel()
            try await turns.wait(until: "Stop reaches a registered lane") { !oracle.isSessionStreaming(ids[1]) }
            XCTAssertTrue(oracle.isSessionStreaming(ids[2]))
            registration.open()
            let turn = try await call.value
            XCTAssertFalse(oracle.isSessionStreaming(ids[2]))
            for stream in [writing, late] {
                let id = await stream.streamID
                let cancelled = try await oracle.aiQueriesService.isStreamCancelledForTesting(XCTUnwrap(id))
                XCTAssertTrue(cancelled)
            }

            let result = await oracle.settleOracleGroup(turn)
            XCTAssertEqual(result.primary.response, "Done")
            XCTAssertEqual(result.oracleResults.map(\.status), [.completed, .cancelled, .cancelled])
            XCTAssertEqual(result.oracleResults.map { $0.error?.partialResponse }, [nil, "Partial", "Late"])
            XCTAssertTrue(result.warnings.isEmpty)
            for (id, answer) in zip(ids, ["Done", "Partial", "Late"]) {
                let saved = try await turns.readChat(id)
                XCTAssertEqual(saved.messages.map(\.rawText), ["Question", answer])
                XCTAssertEqual(saved.oracleLaneOutcome?.answerMessageID, saved.messages.last?.id)
                XCTAssertEqual(saved.oracleLaneOutcome?.turnID, turn.turnID)
                XCTAssertFalse(oracle.isSessionPinnedForTesting(id))
            }
            XCTAssertFalse(OracleViewModel.runningOracleGroupIDs.contains(group.groupID))
        }

        func testGroupStopLeavesANewerQuestionRunningInAFinishedLane() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-newer-turn")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let ids = group.members.map(\.chatID)
            let call = turns.run(group)
            try await turns.answer(ids[0], "Done")
            try await turns.answer(ids[1], "Draft", terminal: nil)
            let replacement = await oracle.sendMessage("New question", sessionID: ids[0], overrideModel: fixture.model)

            call.cancel()
            let result = try await oracle.settleOracleGroup(call.value)
            XCTAssertEqual(result.oracleResults.map(\.status), [.completed, .cancelled])
            guard oracle.activeQueryId(for: ids[0]) == replacement else {
                return XCTFail("Stopping the group cancelled the newer question")
            }
            XCTAssertFalse(oracle.isSessionStreaming(ids[1]))
            try await turns.answer(ids[0], "New answer")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let saved = try await turns.readChat(ids[0])
            XCTAssertEqual(saved.messages.map(\.rawText), ["Question", "Done", "New question", "New answer"])
            XCTAssertEqual(saved.oracleLaneOutcome?.answerMessageID, saved.messages.dropFirst().first?.id)
        }

        func testGroupRestartRejectsALateStreamAndAnOldPackagedPrompt() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-restart")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let ids = group.members.map(\.chatID)
            let first = turns.run(group)
            let opening = OracleTurnGate()
            defer { opening.open() }
            let old = try await turns.packaged(ids[0])
            let packaged = try await turns.packaged(ids[1])
            let opened = await fixture.stream.makeStream()
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                await opening.hold()
                return opened
            }
            turns.release(old)
            try await turns.wait(until: "The provider has opened a stream") { opening.isHolding }
            first.cancel()
            let stopped = try await oracle.settleOracleGroup(first.value)
            XCTAssertEqual(stopped.oracleResults.map(\.status), [.cancelled, .cancelled])
            XCTAssertTrue(stopped.warnings.isEmpty)

            oracle.pinOracleGroup(group)
            for id in ids {
                await oracle.ensureSessionMessagesLoaded(id)
            }
            let second = turns.run(group, question: "Again")
            for id in ids {
                _ = try await turns.packaged(id)
            }
            turns.release(packaged)
            opening.open()
            try await turns.waitForCompletionHandler(old)
            try await turns.waitForCompletionHandler(packaged)
            let cancelled = await oracle.aiQueriesService.isStreamCancelledForTesting(opened.id)
            XCTAssertTrue(cancelled)
            await fixture.stream.finish()
            try await turns.answer(ids[0], "One")
            try await turns.answer(ids[1], "Two")
            let result = try await oracle.settleOracleGroup(second.value)
            XCTAssertEqual(result.oracleResults.map(\.response), ["One", "Two"])
            XCTAssertEqual(turns.submissions.messages.count, 2)
            XCTAssertTrue(turns.submissions.messages.allSatisfy { $0.conversationMessages.map(\.role) == [.user, .assistant, .user] })
        }

        func testGroupKeepsThePrimaryActiveAndLetsOnlyItNameTheTab() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-tab")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let first = await turns.newGroup()
            let group = await turns.newGroup()
            let ids = group.members.map(\.chatID)
            XCTAssertTrue(Set(first.members.map(\.chatID)).isDisjoint(with: ids))
            let blank = await oracle.startNewChatSession(name: "Plan", activateInUI: false, setActiveForTab: false)
            let ordinary = try XCTUnwrap(oracle.sessions.first { $0.id == blank })
            XCTAssertNil(ordinary.oracleGroup)
            let unused = try await oracle.runOracleGroup(membership: first, turnID: UUID()) { _, _ in throw CancellationError() }
            var notifications: [String?] = []
            let skipped = await oracle.settleOracleGroup(unused, notify: { notifications.append($0) })
            XCTAssertTrue(notifications.isEmpty)
            XCTAssertEqual(skipped.warnings.map(\.code), ["result_not_saved", "result_not_saved"])

            let manager = fixture.window.workspaceManager
            XCTAssertTrue(fixture.window.promptManager.renameComposeTab(fixture.tabID, to: "T2"))
            let call = turns.run(group)
            try await turns.answer(ids[1], "Fast")
            XCTAssertEqual(manager.composeTabName(with: fixture.tabID), "T2")
            XCTAssertEqual(manager.activeChatSessionID(forTabID: fixture.tabID), ids[0])
            XCTAssertEqual(oracle.currentSessionID, ids[0])
            try await turns.answer(ids[0], "Slow")
            let result = try await oracle.settleOracleGroup(call.value, notify: { notifications.append($0) })
            XCTAssertEqual(notifications, ["Plan"])
            XCTAssertEqual(manager.composeTabName(with: fixture.tabID), "Plan")
            XCTAssertEqual(result.oracleResults.map(\.response), ["Slow", "Fast"])
        }

        func testGroupWithoutAnswersSkipsTheCompletionNotification() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-notify")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let group = await turns.newGroup(models: ["codex_cli_unknown", "codex_cli_unknown"])
            let turn = try await turns.run(group).value
            var notifications: [String?] = []
            let result = await fixture.window.oracleViewModel.settleOracleGroup(turn, notify: { notifications.append($0) })
            XCTAssertEqual(result.oracleResults.map(\.status), [.failed, .failed])
            XCTAssertTrue(notifications.isEmpty)
        }

        func testUnnamedGroupListsBothLanesUnderTheSuggestedTitle() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-list")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup(name: nil)
            let call = turns.run(group)
            try await turns.answer(group.members[1].chatID, "Fast")
            try await turns.answer(group.members[0].chatID, "<chatName=\"Plan\"/>\nSlow")
            let result = try await oracle.settleOracleGroup(call.value)
            let list = try await oracle.tool_chatList(args: [:])
            let rows = try XCTUnwrap(list["chats"]?.arrayValue)
            for lane in result.oracleResults {
                let row = try XCTUnwrap(rows.first { $0.objectValue?["id"]?.stringValue == lane.chatID }?.objectValue)
                XCTAssertEqual(row["name"]?.stringValue, lane.laneIndex == 0 ? "Plan" : "Plan · Oracle 2")
                XCTAssertEqual(row["oracle_group_id"]?.stringValue, group.groupID.uuidString)
                XCTAssertEqual(row["lane_index"]?.intValue, lane.laneIndex)
                XCTAssertEqual(row["oracle_count"]?.intValue, 2)
            }
            guard case let .text(text, _, _) = ToolOutputFormatter.formatChatList(value: .object(list)).first else {
                return XCTFail("Expected a list of chats")
            }
            XCTAssertTrue(text.contains("lane 2 of 2"))
            XCTAssertTrue(text.contains("a follow-up asks all 2"))
        }

        func testGroupLaneStopAndProviderFailurePreserveTheOtherAnswer() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-one-stop")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup(4)
            let ids = group.members.map(\.chatID)
            let call = turns.run(group)
            try await turns.answer(ids[1], "Stopped", terminal: nil)
            await oracle.cancelStreaming(in: ids[1])
            try await turns.answer(ids[2], "Unfinished", terminal: .incomplete(reason: "limit"))
            try await turns.answer(ids[3], "")
            try await turns.answer(ids[0], "Complete")
            let result = try await oracle.settleOracleGroup(call.value)
            XCTAssertEqual(result.oracleResults.map(\.status), [.completed, .cancelled, .failed, .failed])
            XCTAssertEqual(result.primary.response, "Complete")
            XCTAssertEqual(result.oracleResults[2].error?.partialResponse, "Unfinished")
            XCTAssertEqual(result.oracleResults[3].error?.code, .emptyResponse)
            let failed = try await turns.readChat(ids[2])
            XCTAssertTrue(failed.messages.last?.rawText.contains("limit") == true)
            XCTAssertEqual(failed.oracleLaneOutcome?.status, .failed)
        }

        func testAnsweringLaneRowGivesTheTimeSinceItsRequestBegan() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-time")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let ids = group.members.map(\.chatID)
            let call = turns.run(group)
            let queryID = try await turns.packaged(ids[0])
            let began = try XCTUnwrap(oracle.getChatMessage(withId: queryID)?.timestamp)
            try await turns.answer(ids[1], "Fast")
            try await turns.wait(until: "The second lane is done") { oracle.answeringOracleLanes[group.groupID] == [ids[0]] }

            let rows = AgentOraclePill.LaneButtons(
                oracle: oracle, anchorID: ids[0], tabID: fixture.tabID, agentID: nil, runID: nil, select: { _ in }
            ).lanes
            XCTAssertEqual(rows.map(\.status), ["answering", "Settled · awaiting group"])
            XCTAssertEqual(rows.map(\.answeringSince), [began, nil])
            let later = began.addingTimeInterval(252)
            XCTAssertEqual(AnsweringTimeText.text(label: rows[0].status, since: began, now: later), "answering · 4:12")

            try await turns.answer(ids[0], "Slow")
            _ = try await oracle.settleOracleGroup(call.value)
        }

        func testStoppedLaneIsMarkedInItsChatAndInTheList() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-marks")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup(3)
            let ids = group.members.map(\.chatID)

            let first = turns.run(group)
            try await turns.answer(ids[1], "Cut", terminal: nil)
            await oracle.cancelStreaming(in: ids[1])
            try await turns.answer(ids[2], "Unfinished", terminal: .incomplete(reason: "limit"))
            try await turns.answer(ids[0], "Whole")
            _ = try await oracle.settleOracleGroup(first.value)
            let afterStop = try await laneNotes(of: group, in: oracle)
            XCTAssertEqual(afterStop, ["2 msgs", Self.stoppedLaneNote, "last group answer failed"])
            for (id, isCutOff) in zip(ids, [false, true, false]) {
                let saved = try await turns.readChat(id)
                let answer = try XCTUnwrap(saved.messages.last)
                XCTAssertEqual(oracle.isCutOffAnswer(answer.id), isCutOff, answer.rawText)
            }

            _ = try await oracle.prepareOracleGroup(group, tabContext: nil, activateInUI: false)
            let second = turns.run(group, question: "Again")
            for id in ids {
                _ = try await turns.packaged(id)
            }
            let whileAnswering = try await laneNotes(of: group, in: oracle)
            XCTAssertEqual(whileAnswering, Array(repeating: "answering now", count: 3))
            try await turns.answer(ids[1], "Whole")
            try await turns.wait(until: "The second lane is done") {
                oracle.answeringOracleLanes[group.groupID]?.contains(ids[1]) == false
            }
            let whileWaiting = try await laneNotes(of: group, in: oracle)
            XCTAssertEqual(whileWaiting, ["answering now", "ended, waiting for the other Oracles", "answering now"])
            try await turns.answer(ids[0], "Whole")
            try await turns.answer(ids[2], "Whole")
            _ = try await oracle.settleOracleGroup(second.value)
            let afterAnswers = try await laneNotes(of: group, in: oracle)
            XCTAssertEqual(afterAnswers, Array(repeating: "4 msgs", count: 3))
        }

        func testListOmitsTheOutcomeOfAnEarlierRequestWhileItsGroupIsRunning() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-other-window")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let ids = group.members.map(\.chatID)
            let call = turns.run(group)
            try await turns.answer(ids[1], "Cut", terminal: nil)
            await oracle.cancelStreaming(in: ids[1])
            try await turns.answer(ids[0], "Whole")
            _ = try await oracle.settleOracleGroup(call.value)

            // This window knows of a request in another one only by the running groups that all windows share.
            OracleViewModel.runningOracleGroupIDs.insert(group.groupID)
            defer { OracleViewModel.runningOracleGroupIDs.remove(group.groupID) }
            let elsewhere = try await laneNotes(of: group, in: oracle)
            XCTAssertEqual(elsewhere, Array(repeating: "the group is answering in another window", count: 2))

            // This window's own request has ended in every lane and is being saved.
            oracle.answeringOracleLanes[group.groupID] = []
            defer { oracle.answeringOracleLanes[group.groupID] = nil }
            let saved = try await laneNotes(of: group, in: oracle)
            XCTAssertEqual(saved, ["2 msgs", Self.stoppedLaneNote])
            let index = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == ids[1] })
            oracle.sessions[index].oracleLaneOutcome = nil
            let unsaved = try await laneNotes(of: group, in: oracle)
            XCTAssertEqual(unsaved, ["2 msgs", "2 msgs"], "the file's older outcome was listed")
        }

        private static let stoppedLaneNote =
            "the group's last request was stopped before this Oracle finished, so its answer may be missing or cut off"

        /// What follows "a follow-up asks all" in each lane's line. A line without a note goes on with its message count.
        private func laneNotes(of group: OracleGroupMembership, in oracle: OracleViewModel) async throws -> [String] {
            let list = try await oracle.tool_chatList(args: [:])
            guard case let .text(text, _, _) = ToolOutputFormatter.formatChatList(value: .object(list)).first else { return [] }
            return try group.members.indices.map { index in
                let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("lane \(index + 1) of \(group.members.count)") })
                return line.components(separatedBy: " — ")[2]
            }
        }

        func testFollowUpAfterAStopNamesTheStoppedOracle() async throws {
            for tool in [MCPWindowToolName.oracleSend, MCPWindowToolName.askOracle] {
                let fixture = try await makeAnsweringOracles(for: tool).0
                let turns = makeTurnDriver(for: fixture)
                let oracle = fixture.window.oracleViewModel
                fixture.configureRoster([fixture.model.rawValue])
                let first = turns.call(["message": .string("First"), "new_chat": .bool(true)], through: tool)
                let group = try await turns.startedGroup()
                let ids = group.members.map(\.chatID)
                try await turns.answer(ids[1], "Cut", terminal: nil)
                await oracle.cancelStreaming(in: ids[1])
                try await turns.answer(ids[0], "Whole")
                _ = try await turns.outcome(of: first).get()
                if tool == MCPWindowToolName.askOracle {
                    // The stop belongs to the group, so an agent's next run hears of it too.
                    await startNextRun(in: fixture)
                }

                for (question, followsAStop) in [("Second", true), ("Third", false)] {
                    let listed = try await laneNotes(of: group, in: oracle)
                    XCTAssertEqual(listed.contains(Self.stoppedLaneNote), followsAStop, "\(tool): the list before \(question)")
                    let call = turns.call(["message": .string(question), "chat_id": .string(ids[0].uuidString)], through: tool)
                    for id in ids {
                        try await turns.answer(id, "Whole")
                    }
                    let reply = try await turns.outcome(of: call).get()
                    let text = ToolOutputFormatter.oracleReplyText(toolName: tool, value: reply)
                    let notes = text.split(separator: "\n").filter {
                        $0.contains("previous request was stopped, these Oracles hadn't finished: Oracle 2.")
                    }
                    XCTAssertEqual(notes.count, followsAStop ? 1 : 0, "\(tool): the reply to \(question)")
                }
            }
        }

        func testOnlyAReplyWithoutTextBesideAToolRequestFailsItsLane() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-tool-request")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let request = oracleToolRequestReply
            let replies = [
                "Answer",
                "<chatName=\"Review\"/>\n\n\(request)",
                "Answer\n\n\(request)",
                "\(request)\n\nAnswer",
                "\(request)\nAnswer\n\(request)"
            ]
            let group = await turns.newGroup(replies.count)
            let ids = group.members.map(\.chatID)
            let call = turns.run(group)
            for (id, reply) in zip(ids, replies) {
                try await turns.answer(id, reply)
            }
            let result = try await oracle.settleOracleGroup(call.value)

            let reason = "asked to run a tool instead of answering"
            XCTAssertEqual(result.oracleResults.map(\.status), [.completed, .failed, .completed, .completed, .completed])
            XCTAssertEqual(result.oracleResults.map(\.response), [replies[0], nil, replies[2], replies[3], replies[4]])
            XCTAssertEqual(result.oracleResults[1].error?.message, reason)
            XCTAssertNil(result.oracleResults[1].error?.partialResponse)
            let saved = try await turns.readChat(ids[1])
            XCTAssertEqual(saved.oracleLaneOutcome?.status, .failed)
            XCTAssertEqual(saved.oracleLaneOutcome?.message, reason)
        }

        func testSingleOracleThatOnlyRequestsAToolReturnsAnErrorAndMarksTheReply() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "single-tool-request")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let turn = try await turns.start("Question", in: fixture.sessionID)
            try await turns.answer(fixture.sessionID, oracleToolRequestReply)

            let reason = "asked to run a tool instead of answering"
            let outcome = try await turns.outcome(of: turn)
            XCTAssertThrowsError(try outcome.get()) { XCTAssertEqual($0.localizedDescription, reason) }
            XCTAssertEqual(
                fixture.window.oracleViewModel.messagesSnapshot(for: fixture.sessionID).map(\.content),
                ["Question", "\(oracleToolRequestReply)\n\n--\nError:\n\(reason)"]
            )
        }

        func testGroupInterruptionHidesOldResultsEvenAfterAnOrdinaryEdit() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-interrupted")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let ids = group.members.map(\.chatID)
            let first = turns.run(group)
            for id in ids {
                try await turns.answer(id, "First")
            }
            let previous = try await first.value
            _ = await oracle.settleOracleGroup(previous)
            oracle.pinOracleGroup(group)
            for id in ids {
                await oracle.ensureSessionMessagesLoaded(id)
            }

            let beforeLast = OracleTurnGate()
            defer { beforeLast.open() }
            let next = turns.run(group, question: "Second", beforeLast: beforeLast)
            try await turns.answer(ids[0], "New")
            try await turns.wait(until: "Last lane has not sent a question") { beforeLast.isHolding }
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let changed = try await turns.readChat(ids[0])
            XCTAssertEqual(changed.messages.suffix(2).map(\.rawText), ["Second", "New"])
            XCTAssertNil(changed.oracleLaneOutcome)
            next.cancel()
            beforeLast.open()
            let interrupted = try await next.value
            XCTAssertNil(interrupted.queryIDs[ids[1]])

            // Read the files as a new process would, with no in-memory record of the latest turn.
            oracle.latestOracleTurnIDs.removeAll()
            func checkFiles() async throws {
                for id in ids {
                    let chat = try await turns.readChat(id)
                    if id == ids[1] {
                        XCTAssertEqual(chat.oracleLaneOutcome?.turnID, previous.turnID)
                        XCTAssertFalse(chat.messages.contains { $0.rawText == "Second" })
                    }
                    try await oracle.loadChatSession(from: XCTUnwrap(chat.fileURL))
                    XCTAssertNil(oracle.latestOracleLaneOutcome(for: chat))
                }
            }
            try await checkFiles()
            _ = await oracle.sendMessage("By hand", sessionID: ids[1], overrideModel: fixture.model)
            try await turns.answer(ids[1], "Edited")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            try await checkFiles()
            let result = await oracle.settleOracleGroup(interrupted)
            XCTAssertEqual(result.warnings.map(\.message), ["No result saved for Oracle 2."])
        }

        func testForkOfASettledLaneKeepsTheGroupResults() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-fork-lane")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let ids = group.members.map(\.chatID)
            let beforeLast = OracleTurnGate()
            defer { beforeLast.open() }
            let call = turns.run(group, beforeLast: beforeLast)
            try await turns.answer(ids[0], "First answer")
            try await turns.wait(until: "Only the last lane is answering") { oracle.answeringOracleLanes[group.groupID] == [ids[1]] }

            let answer = try XCTUnwrap(oracle.messagesSnapshot(for: ids[0]).last)
            let forked = await oracle.forkChatSession(from: answer.id, in: ids[0])
            let fork = try XCTUnwrap(forked)
            XCTAssertEqual(oracle.messagesSnapshot(for: fork).last?.id, answer.id)
            beforeLast.open()
            try await turns.answer(ids[1], "Second answer")
            let turn = try await call.value
            let result = await oracle.settleOracleGroup(turn)
            XCTAssertEqual(result.warnings.map(\.message), [])

            await oracle.loadSessionsFromWorkspace()
            for id in ids {
                let chat = try XCTUnwrap(oracle.sessions.first { $0.id == id })
                let outcome = oracle.latestOracleLaneOutcome(for: chat)
                XCTAssertEqual(outcome?.turnID, turn.turnID)
                XCTAssertEqual(outcome?.status, .completed)
            }
        }

        func testGroupSaveDropsTheOutcomeOfAnAnswerRemovedDuringTheWrite() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-remove-answer")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let call = turns.run(group)
            for member in group.members {
                try await turns.answer(member.chatID, "Answered")
            }

            let turn = try await call.value
            let id = group.members[0].chatID
            let result = await oracle.settleOracleGroup(turn, saveSession: { chat in
                let url = try await oracle.autosaveSession(chat)
                if chat.id == id, let answerID = chat.oracleLaneOutcome?.answerMessageID {
                    await oracle.removeMessage(answerID, from: id)
                }
                return url
            })
            XCTAssertEqual(result.warnings.map(\.message), ["No result saved for Oracle 1."])
            let saved = try await turns.readChat(id)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Question"])
            XCTAssertNil(saved.oracleLaneOutcome)
        }

        func testDeletingAnAnswerDuringAGroupsLastSaveDoesNotRedirectTheNextQuestion() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-remove-keeps-place")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let (agentID, runID) = (UUID(), UUID())
            let other = try await openOldChat(in: fixture, agentID: agentID, runID: runID)
            oracle.pinSession(other.id)
            defer { oracle.unpinSession(other.id) }
            let group = await turns.newGroup()
            let call = turns.run(group)
            for member in group.members {
                try await turns.answer(member.chatID, "Answered")
            }
            let turn = try await call.value
            for index in oracle.sessions.indices where oracle.sessions[index].oracleGroup == group {
                oracle.sessions[index].agentModeSessionID = agentID
                oracle.sessions[index].agentModeRunID = runID
            }
            // While a chat of the user is in front, the agent's question goes to the agent's newest chat.
            let front = try await openOldChat(in: fixture)

            let last = group.members[1].chatID
            var expected: [Date] = []
            let result = await oracle.settleOracleGroup(turn, saveSession: { chat in
                let url = try await oracle.autosaveSession(chat)
                guard chat.id == last, expected.isEmpty, let answerID = chat.oracleLaneOutcome?.answerMessageID else { return url }
                // This save ended the group's turn, so its time counts, and the later saves don't change it.
                expected = try await [chat.savedAt, oracle.chatData.loadChatSession(from: url).savedAt]
                await oracle.removeMessage(answerID, from: last)
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                // The agent's other chat gets a newer answer before the group's chat is saved again without its status.
                await self.change(other.messages[1], of: other, in: fixture)
                return url
            })
            XCTAssertEqual(result.warnings.map(\.message), ["No result saved for Oracle 2."])
            let saved = try await turns.readChat(last)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Question"])
            XCTAssertNil(saved.oracleLaneOutcome)
            let row = try XCTUnwrap(oracle.sessions.first { $0.id == last })
            XCTAssertEqual([row.savedAt, saved.savedAt], expected, "The times in the window and in the file")

            for step in ["after the save", "after a reload"] {
                let next = try await nextQuestionsChat(in: fixture, agentID: agentID, runID: runID)
                XCTAssertEqual(next, other.id, step)
                await oracle.loadSessionsFromWorkspace()
                await oracle.switchToSession(front.id)
            }
        }

        func testAQuestionSentDuringATimeoutsSavesMovesTheChat() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "timeout-question")
            addTeardownBlock { await fixture.cleanup() }
            // Holds the answers, so that only the questions change the chat.
            _ = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let chat = try await openOldChat(in: fixture)
            var times: [Date] = []
            try await oracle.persistContextBuilderTimeoutResponse(
                "Partial answer", queryID: chat.messages[1].id, sessionID: chat.id,
                saveSession: { session in
                    times.append(session.savedAt)
                    let sent = await oracle.sendMessage("Question \(times.count)", sessionID: chat.id, overrideModel: fixture.model)
                    XCTAssertNotNil(sent)
                    return try await oracle.autosaveSession(session)
                }
            )
            let row = try XCTUnwrap(oracle.sessions.first { $0.id == chat.id })
            XCTAssertEqual(row.messages.filter(\.isUser).map(\.rawText), ["Question", "Question 1", "Question 2"])
            times.append(row.savedAt)
            XCTAssertEqual(times.count, 3)
            XCTAssertTrue(zip(times, times.dropFirst()).allSatisfy(<), "The times of the first save, the second save and the row: \(times)")
        }

        func testGroupsLastSaveMovesItsPlaceAndKeepsADeletedQuestionDeleted() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-remove-question")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let id = group.members[0].chatID
            oracle.pinSession(id)
            defer { oracle.unpinSession(id) }
            let call = turns.run(group)
            for member in group.members {
                try await turns.answer(member.chatID, "Answered")
            }
            let turn = try await call.value
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let answered = try await turns.readChat(id)

            _ = await oracle.settleOracleGroup(turn, saveSession: { chat in
                let url = try await oracle.autosaveSession(chat)
                if chat.id == id {
                    await oracle.removeMessage(chat.messages[0].id, from: id)
                }
                return url
            })
            let row = try XCTUnwrap(oracle.sessions.first { $0.id == id })
            XCTAssertEqual(row.messages.map(\.rawText), ["Answered"])
            let saved = try await turns.readChat(id)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Answered"])
            // The popover lists a group at the time of its first chat, and the last answer can come from another one.
            XCTAssertGreaterThan(row.savedAt, answered.savedAt)
            XCTAssertGreaterThan(saved.savedAt, answered.savedAt)
        }

        func testAGroupsLastSaveClearsOnlyTheMarkOfAnEarlierSave() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-save-marks")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup()
            let (first, second) = (group.members[0].chatID, group.members[1].chatID)
            let call = turns.run(group)
            for member in group.members {
                try await turns.answer(member.chatID, "Answered")
            }
            let turn = try await call.value
            // The save after a timeout in the first chat fails.
            do {
                try await oracle.persistContextBuilderTimeoutResponse(
                    "Partial answer", queryID: XCTUnwrap(turn.queryIDs[first]), sessionID: first,
                    saveSession: { _ in throw CocoaError(.fileWriteOutOfSpace) }
                )
                XCTFail("Expected the failed save to throw")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteOutOfSpace)
            }
            let questionID = try XCTUnwrap(oracle.messagesSnapshot(for: second).first?.id)
            let result = await oracle.settleOracleGroup(turn, saveSession: { chat in
                let url = try await oracle.autosaveSession(chat)
                guard chat.id == second else { return url }
                // The second chat is edited during its last save, and the save of the edit fails.
                let folder = url.deletingLastPathComponent().path
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
                oracle.updateMessage(withId: questionID) { $0.updateContent("Edited question") }
                oracle.autosaveChatHistory(for: second)
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
                return url
            })
            XCTAssertEqual(result.warnings, [])

            // Only a chat that doesn't count as unsaved takes a turn from another window.
            for id in [first, second] {
                var saved = try await turns.readChat(id)
                saved.messages.append(StoredMessage(isUser: true, rawText: "From another window", sequenceIndex: 2))
                oracle.refreshOracleChat(saved)
            }
            XCTAssertEqual(oracle.messagesSnapshot(for: first).map(\.content), ["Question", "Partial answer", "From another window"])
            XCTAssertEqual(oracle.messagesSnapshot(for: second).map(\.content), ["Edited question", "Answered"])
        }

        func testGroupReportsARefusedSaveWithoutLosingTheAnswer() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "group-save")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let group = await turns.newGroup(models: ["codex_cli_unknown", fixture.model.rawValue])
            let ids = group.members.map(\.chatID)
            let call = turns.run(group)
            try await turns.answer(ids[1], "Answer")
            let turn = try await call.value
            let saving = OracleTurnGate()
            defer { saving.open() }
            let settlement = Task {
                await oracle.settleOracleGroup(turn, saveSession: { chat in
                    if chat.id == ids[1] {
                        await saving.hold()
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    return try await oracle.autosaveSession(chat)
                })
            }
            try await turns.wait(until: "The last save is in progress") { saving.isHolding }
            XCTAssertTrue(OracleViewModel.runningOracleGroupIDs.contains(group.groupID))
            XCTAssertTrue(oracle.isSessionPinnedForTesting(ids[0]))
            saving.open()
            let result = await settlement.value
            XCTAssertEqual(result.primary.error?.code, .modelUnavailable)
            let primary = try await turns.readChat(ids[0])
            XCTAssertEqual(primary.messages.map(\.rawText), try ["Question", "Error: " + XCTUnwrap(result.primary.error?.message)])
            XCTAssertEqual(primary.oracleLaneOutcome?.answerMessageID, primary.messages.last?.id)
            XCTAssertEqual(oracle.latestOracleLaneOutcome(for: primary)?.status, .failed)
            XCTAssertEqual(result.oracleResults[1].response, "Answer")
            XCTAssertEqual(result.oracleResults[1].providerID, "openAI")
            XCTAssertEqual(result.warnings, [.init(code: "result_not_saved", message: "No result saved for Oracle 2.")])
            let second = try await turns.readChat(ids[1])
            XCTAssertNil(second.oracleLaneOutcome)
            XCTAssertNil(oracle.sessions.first { $0.id == ids[1] }?.oracleLaneOutcome)
        }

        func testOracleReplyNamesOnlyADefaultTab() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "reply-names-default-tab")
            addTeardownBlock { await fixture.cleanup() }
            let oracle = fixture.window.oracleViewModel
            let manager = fixture.window.workspaceManager
            // Only a chat named exactly "New Chat" takes a title from a reply, so every turn goes to the
            // fixture's own chat rather than one made with `new_chat`.
            let chatID = fixture.sessionID.uuidString
            func sendReply(_ reply: String) async throws {
                let send = Task { @MainActor in
                    try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
                        try await fixture.window.mcpServer.executeOracleSendForTesting(args: [
                            "message": .string("Question"),
                            "mode": .string("chat"),
                            "chat_id": .string(chatID)
                        ])
                    }
                }
                // A send that ends before it opens the stream also ends the wait, so its error fails the test.
                let openedOrEnded = expectation(description: "The stream opened or the send ended")
                openedOrEnded.assertForOverFulfill = false
                Task {
                    await fixture.stream.waitUntilReady()
                    openedOrEnded.fulfill()
                }
                Task {
                    _ = await send.result
                    openedOrEnded.fulfill()
                }
                await fulfillment(of: [openedOrEnded], timeout: 60)
                await fixture.stream.yield(ChatStreamOutput(text: reply, reasoning: nil, tokens: ChatTokenInfo()))
                await fixture.stream.yield(ChatStreamOutput(
                    text: "",
                    reasoning: nil,
                    tokens: ChatTokenInfo(),
                    terminalOutcome: .completed
                ))
                await fixture.stream.finish()
                _ = try await send.value
            }
            func chatName() -> String? {
                oracle.sessions.first { $0.id == fixture.sessionID }?.name
            }
            XCTAssertTrue(fixture.window.promptManager.renameComposeTab(fixture.tabID, to: "T2"))
            XCTAssertEqual(chatName(), "New Chat")

            try await sendReply("An answer without a title.")
            XCTAssertEqual(manager.composeTabName(with: fixture.tabID), "T2", "The chat's placeholder name is not a title")
            XCTAssertEqual(chatName(), "New Chat")

            try await sendReply("<chatName=\"Useful title\"/>\nAn answer with a title.")
            XCTAssertEqual(chatName(), "Useful title")
            XCTAssertEqual(manager.composeTabName(with: fixture.tabID), "Useful title")

            XCTAssertTrue(fixture.window.promptManager.renameComposeTab(fixture.tabID, to: "Chosen"))
            try await sendReply("<chatName=\"Another title\"/>\nAn answer after a rename by hand.")
            XCTAssertEqual(manager.composeTabName(with: fixture.tabID), "Chosen")
        }

        func testFollowUpMarksOnlyUnansweredQuestionsInTheProviderRequest() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "unanswered-question")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let chat = fixture.sessionID

            let complete = try await turns.start("Answered", in: chat)
            try await finish(complete, in: fixture, turns: turns)
            let answer = Self.replacementChunks.joined()
            let partial = try await turns.startPartialAnswer("Partial reply")
            let afterComplete = try XCTUnwrap(turns.submissions.messages.last).conversationMessages
            XCTAssertEqual(afterComplete.map(\.role), [.user, .assistant, .user])
            XCTAssertEqual(afterComplete.map(\.content), ["Answered", answer, "<user_instructions>\nFirst question\n</user_instructions>"])

            await oracle.cancelAIResponse(in: chat)
            try await assertCancelled(turns.outcome(of: partial))
            await fixture.stream.finish()
            let stopped = try await turns.start("Unanswered", in: chat)
            try await turns.submit(stopped, to: fixture.stream)
            let history = ["Answered", answer, "First question", "Partial reply"]
            let afterPartial = try XCTUnwrap(turns.submissions.messages.last).conversationMessages
            XCTAssertEqual(afterPartial.map(\.role), [.user, .assistant, .user, .assistant, .user])
            XCTAssertEqual(afterPartial.map(\.content), history + ["<user_instructions>\nUnanswered\n</user_instructions>"])

            let replacement = try await turns.start("Follow-up", in: chat)
            try await assertCancelled(turns.outcome(of: stopped))
            await fixture.stream.finish()
            try await finish(replacement, in: fixture, turns: turns)
            let request = try XCTUnwrap(turns.submissions.messages.last).conversationMessages
            XCTAssertEqual(request.map(\.role), [.user, .assistant, .user, .assistant, .user, .assistant, .user])
            XCTAssertEqual(request.map(\.content), history + [
                "Unanswered",
                "(This request was stopped before it was answered. Don't answer it unless a later message asks for it.)",
                "<user_instructions>\nFollow-up\n</user_instructions>"
            ])
            XCTAssertEqual(oracle.messagesSnapshot(for: chat).map(\.content), history + ["Unanswered", "Follow-up", answer])
        }

        func testCancelledPackagingTurnCannotStopItsReplacement() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "cancelled-packaging-turn")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let first = try await turns.start("First question", in: fixture.sessionID)
            let second = try await turns.start("Second question", in: fixture.sessionID)
            XCTAssertNotEqual(first.queryID, second.queryID)
            try await assertCancelled(turns.outcome(of: first))
            markControls(of: second, in: fixture)

            turns.release(first.queryID)
            try await turns.waitUntilHandled(first)
            assertChat(of: fixture, stillAnswers: second, after: ["First question", "Second question"])
            XCTAssertEqual(turns.submissions.messages.count, 0)

            try await finish(second, in: fixture, turns: turns)
            XCTAssertEqual(turns.submissions.messages.count, 1)
        }

        func testStaleTransportFailureLeavesChatUntouchedAndEndsTheCall() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "stale-transport-failure")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel

            let replaced = try await turns.start("First question", in: fixture.sessionID)
            let replacedFailure = try await turns.submitToFailingTransport(replaced)
            let second = try await turns.start("Second question", in: fixture.sessionID)
            try await assertCancelled(turns.outcome(of: replaced))
            markControls(of: second, in: fixture)
            replacedFailure.open()
            try await turns.waitUntilHandled(replaced)
            assertChat(of: fixture, stillAnswers: second, after: ["First question", "Second question"])
            try await finish(second, in: fixture, turns: turns)

            // Reloading the workspace's chats drops the running turn without ending its call.
            let unloaded = try await turns.start("Third question", in: fixture.sessionID)
            let unloadedFailure = try await turns.submitToFailingTransport(unloaded)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            await oracle.loadSessionsFromWorkspace()
            let reloaded = oracle.messagesSnapshot(for: fixture.sessionID)
            XCTAssertEqual(
                reloaded.map(\.content),
                ["First question", "Second question", Self.replacementChunks.joined()]
            )
            unloadedFailure.open()
            try await turns.waitUntilHandled(unloaded)
            try await assertCancelled(turns.outcome(of: unloaded))
            XCTAssertEqual(oracle.messagesSnapshot(for: fixture.sessionID).map(\.id), reloaded.map(\.id))
        }

        func testLateStreamEndCannotClearTheReplacement() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "late-stream-end")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel

            let first = try await turns.start("First question", in: fixture.sessionID)
            let firstStream = OracleControlledStream()
            try await turns.submit(first, to: firstStream)
            let reasoningArrived = expectation(description: "The first turn received reasoning")
            let observerID = oracle.addMessageLifecycleActivityObserver(for: first.queryID) { event in
                if event.kind == .streamActivity {
                    reasoningArrived.fulfill()
                }
            }
            defer { oracle.removeMessageLifecycleActivityObserver(for: first.queryID, observerID: observerID) }
            await firstStream.yield(ChatStreamOutput(text: "", reasoning: "Thinking", tokens: ChatTokenInfo()))
            await fulfillment(of: [reasoningArrived], timeout: OracleTurnDriver.timeout)

            let second = try await turns.start("Second question", in: fixture.sessionID)
            try await assertCancelled(turns.outcome(of: first))
            markControls(of: second, in: fixture)
            await firstStream.finish()
            try await turns.waitUntilHandled(first)
            assertChat(of: fixture, stillAnswers: second, after: ["First question", "Second question"])

            try await finish(second, in: fixture, turns: turns)
        }

        func testStoppingForTabCloseOrWorkspaceSwitchPreservesOracleTranscript() async throws {
            struct Case {
                let name: String
                let closesTab: Bool
                /// `nil` stops the turn before its prompt reaches the provider.
                let visibleAnswer: String?
                let savedAnswer: String?
            }
            let indented = "    return result\n"
            let cases = [
                Case(name: "close before submission", closesTab: true, visibleAnswer: nil, savedAnswer: nil),
                Case(name: "close with text", closesTab: true, visibleAnswer: indented, savedAnswer: indented),
                Case(name: "close with blank text", closesTab: true, visibleAnswer: "  \n", savedAnswer: nil),
                Case(name: "switch with text", closesTab: false, visibleAnswer: "Partial", savedAnswer: "Partial")
            ]
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "interrupted-transcript")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let prompts = fixture.window.promptManager

            for testCase in cases {
                let createdTab = await prompts.createBackgroundComposeTab(strategy: .blank, name: testCase.name)
                let tabID = try XCTUnwrap(createdTab, testCase.name).id
                await prompts.switchComposeTab(tabID)
                // Closing the previous case's tab removed the connection's binding.
                try fixture.window.mcpServer.bindTabForConnection(
                    connectionID: fixture.connectionID,
                    clientName: nil,
                    tabID: tabID,
                    workspaceID: fixture.workspaceID,
                    windowID: fixture.window.windowID
                )
                let createdSessionID = await oracle.startNewChatSession()
                let sessionID = try XCTUnwrap(createdSessionID, testCase.name)
                let question = "Question to \(testCase.name)"
                let turn = try await turns.start(question, in: sessionID)
                let stream = OracleControlledStream()
                if let visibleAnswer = testCase.visibleAnswer {
                    try await turns.submit(turn, to: stream)
                    await stream.yield(ChatStreamOutput(text: visibleAnswer, reasoning: nil, tokens: ChatTokenInfo()))
                    try await turns.wait(until: "\(testCase.name): the answer is visible") {
                        oracle.messagesSnapshot(for: sessionID).last?.content == visibleAnswer
                    }
                }
                XCTAssertEqual(
                    oracle.messagesSnapshot(for: sessionID).map(\.content),
                    [question, testCase.visibleAnswer ?? ""],
                    testCase.name
                )

                if testCase.closesTab {
                    let report = await prompts.closeComposeTab(tabID)
                    XCTAssertEqual(report.removedComposeTabIDs, [tabID], testCase.name)
                } else {
                    await fixture.window.workspaceManager.cancelActiveSessions()
                }
                try await assertCancelled(turns.outcome(of: turn))
                await oracle.drainTrackedAutosaves(for: fixture.workspaceID)

                // The producer is still held or streaming, so only the stop can have saved the chat.
                if let fileURL = oracle.sessions.first(where: { $0.id == sessionID })?.fileURL {
                    let saved = try await oracle.chatData.loadChatSession(from: fileURL).messages
                    XCTAssertEqual(saved.map(\.rawText), [question, testCase.savedAnswer].compactMap(\.self), testCase.name)
                    XCTAssertEqual(
                        saved.filter { !$0.isUser }.map(\.id),
                        testCase.savedAnswer == nil ? [] : [turn.queryID],
                        testCase.name
                    )
                } else {
                    XCTFail("\(testCase.name): the interrupted chat was not saved")
                }
                turns.release(turn.queryID)
                await stream.finish()
                try await turns.waitUntilHandled(turn)
            }
        }

        func testDeletingAChatStopsATurnStartedWhileItsFileIsDeleted() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "turn-started-during-deletion")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let (late, fileURL) = try await startDuringDeletion(in: fixture, turns: turns)
            turns.release(fixture.sessionID)
            try await turns.wait(until: "The chat is removed") { !oracle.sessions.contains { $0.id == fixture.sessionID } }
            XCTAssertFalse(oracle.isSessionStreaming(fixture.sessionID), "chat is idle")
            XCTAssertFalse(fixture.window.workspaceManager.isChatBusy, "workspace is idle")
            // The producer is still held, so only the deletion can have ended the call.
            try await assertCancelled(turns.outcome(of: late))

            turns.release(late.queryID)
            try await turns.waitUntilHandled(late)
            XCTAssertEqual(turns.submissions.messages.count, 1, "only the first question was submitted")
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "the deleted chat stays deleted")
        }

        func testCancellationOfPartialReplyCannotRecreateDeletedChat() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "partial-during-deletion")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let (late, fileURL) = try await startDuringDeletion(in: fixture, turns: turns)
            let (stream, continuation) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
            defer { continuation.finish() }
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in (UUID(), stream) }
            turns.release(late.queryID)
            continuation.yield(ChatStreamOutput(text: "Partial", reasoning: nil, tokens: ChatTokenInfo()))
            try await turns.wait(until: "Partial text is visible") {
                oracle.messagesSnapshot(for: fixture.sessionID).last?.content == "Partial"
            }

            turns.pauseStop = true
            turns.release(fixture.sessionID)
            try await turns.wait(until: "Deletion is stopping the provider") { turns.isHeld(late.queryID) }
            let fresh = await oracle.startNewChatSession(name: "Fresh chat")
            XCTAssertNotEqual(try XCTUnwrap(fresh), fixture.sessionID)
            continuation.finish(throwing: CancellationError())
            try await turns.waitUntilHandled(late)
            turns.release(late.queryID)
            try await turns.wait(until: "The chat is removed") { !oracle.sessions.contains { $0.id == fixture.sessionID } }
            try await assertCancelled(turns.outcome(of: late))
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        }

        func testReplyCompletedDuringDeletionCannotRecreateChat() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "completion-during-deletion")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let (late, fileURL) = try await startDuringDeletion(in: fixture, turns: turns)
            try await finish(late, in: fixture, turns: turns)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            turns.release(fixture.sessionID)
            try await turns.wait(until: "The chat is removed") { !oracle.sessions.contains { $0.id == fixture.sessionID } }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        }

        func testNewChatDuringDeletionKeepsItsOwnAnswer() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "blank-chat-deletion")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let seed = try await oracle.createSession(named: nil, tabID: fixture.tabID)
            oracle.autosaveChatHistory(for: seed.id, force: true)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let blank = try XCTUnwrap(oracle.sessions.first { $0.id == seed.id })
            let oldURL = try XCTUnwrap(blank.fileURL)
            let deletion = Task { await oracle.deleteSession(blank) }
            try await turns.wait(until: "The blank chat's file is gone") { turns.isHeld(blank.id) }

            oracle.setOracleTurnObserverForTesting(nil)
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                (UUID(), AsyncThrowingStream { output in
                    output.yield(ChatStreamOutput(
                        text: "New answer",
                        reasoning: nil,
                        tokens: ChatTokenInfo(),
                        terminalOutcome: .completed
                    ))
                    output.finish()
                })
            }
            let result = try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
                try await fixture.window.mcpServer.executeOracleSendForTesting(args: [
                    "message": .string("New question"),
                    "mode": .string("chat"),
                    "new_chat": .bool(true)
                ])
            }
            guard case let .object(reply) = result else { return XCTFail("Expected an Oracle reply") }
            XCTAssertEqual(reply["response"]?.stringValue, "New answer")
            let chatID = try XCTUnwrap(reply["chat_id"]?.stringValue)
            XCTAssertNotEqual(chatID, blank.shortID)
            turns.release(blank.id)
            await deletion.value
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
            let newURL = try XCTUnwrap(oracle.sessions.first { $0.shortID == chatID }?.fileURL)
            let saved = try await oracle.chatData.loadChatSession(from: newURL)
            XCTAssertEqual(saved.messages.map(\.rawText), ["New question", "New answer"])
        }

        func testSendAbortsIfChatDisappearsWhileStoppingPreviousTurn() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "send-to-removed-chat")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let (late, _) = try await startDuringDeletion(in: fixture, turns: turns)
            let publication = OracleTurnGate()
            defer { publication.open() }
            turns.emptyStop = publication
            let send = Task {
                await oracle.sendMessage("Follow-up", sessionID: fixture.sessionID, overrideModel: fixture.model)
            }
            try await turns.wait(until: "The send is stopping the previous turn") { publication.isHolding }
            turns.release(fixture.sessionID)
            try await turns.wait(until: "The chat is removed") { !oracle.sessions.contains { $0.id == fixture.sessionID } }
            publication.open()
            let queryID = await send.value
            XCTAssertNil(queryID)
            XCTAssertFalse(oracle.isSessionStreaming(fixture.sessionID))
            turns.release(late.queryID)
            try await turns.waitUntilHandled(late)
        }

        func testEmptyStopCannotSaveReplacementPlaceholder() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "empty-stop")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let first = try await turns.start("First question", in: fixture.sessionID)
            let publication = OracleTurnGate()
            defer { publication.open() }
            turns.emptyStop = publication
            let stop = Task { await oracle.cancelAIResponse(in: fixture.sessionID) }
            try await turns.wait(until: "Stop published cancellation") { publication.isHolding }
            try await assertCancelled(turns.outcome(of: first))
            turns.release(first.queryID)
            try await turns.waitUntilHandled(first)
            XCTAssertTrue(turns.submissions.messages.isEmpty, "The cancelled prompt reached the provider")
            let second = try await turns.start("Second question", in: fixture.sessionID)
            publication.open()
            await stop.value
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let url = try XCTUnwrap(oracle.sessions.first { $0.id == fixture.sessionID }?.fileURL)
            let saved = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(saved.messages.map(\.rawText), ["First question"])
            try await finish(second, in: fixture, turns: turns)
        }

        func testEmptyStopRejectsAStreamThatOpensDuringCancellation() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "late-stream-open")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let turn = try await turns.start("First question", in: fixture.sessionID)
            let opening = OracleTurnGate()
            let publication = OracleTurnGate()
            defer {
                opening.open()
                publication.open()
            }
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                await opening.hold()
                return (UUID(), AsyncThrowingStream(unfolding: {
                    XCTFail("The cancelled turn started reading the new stream")
                    return nil
                }))
            }
            turns.release(turn.queryID)
            try await turns.wait(until: "The provider is opening the stream") { opening.isHolding }
            turns.emptyStop = publication
            let stop = Task { await oracle.cancelAIResponse(in: fixture.sessionID) }
            try await turns.wait(until: "Stop published cancellation") { publication.isHolding }
            opening.open()
            try await turns.waitUntilHandled(turn)
            XCTAssertEqual(oracle.activeQueryId(for: fixture.sessionID), turn.queryID, "Only Stop may finish cleanup")
            publication.open()
            await stop.value
            try await assertCancelled(turns.outcome(of: turn))
            XCTAssertEqual(oracle.messagesSnapshot(for: fixture.sessionID).map(\.content), ["First question"])
        }

        func testTabCloseAndCancelAllStopReplacementsInTheSameChat() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "stop-replacement")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            for closesTab in [false, true] {
                let first = try await turns.startPartialAnswer("Partial")
                turns.pauseStop = true
                let stop = Task { await turns.stopChats(closingTab: closesTab) }
                try await turns.wait(until: "Stop is waiting for the provider") { turns.isHeld(first.queryID) }
                turns.pauseStop = false
                // Tab closure can already have unbound the MCP connection.
                let response = await oracle.sendMessage("Follow-up", sessionID: fixture.sessionID, overrideModel: fixture.model)
                let next = try XCTUnwrap(response)
                try await turns.wait(until: "The replacement is ready") { turns.isHeld(next) }
                turns.release(first.queryID)
                await stop.value
                if oracle.isSessionStreaming(fixture.sessionID) {
                    XCTFail(closesTab ? "Tab close left the replacement running" : "Cancel all left the replacement running")
                    await oracle.cancelAIResponse(in: fixture.sessionID)
                }
                turns.release(next)
                await fixture.stream.finish()
                try await turns.waitUntilHandled(first)
            }
        }

        func testTabCloseAndCancelAllRecheckEarlierChatsWhileStoppingAnother() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "stop-earlier-chat")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let other = try await oracle.createSession(named: "Other chat", tabID: fixture.tabID)
            let targets = [fixture.sessionID, other.id]
            for closesTab in [false, true] {
                let first = try await turns.start("Question one", in: fixture.sessionID)
                let second = try await turns.start("Question two", in: other.id)
                let firstStop = OracleTurnGate()
                let secondStop = OracleTurnGate()
                defer {
                    firstStop.open()
                    secondStop.open()
                }
                turns.emptyStop = firstStop
                let stop = Task { await turns.stopChats(closingTab: closesTab) }
                try await turns.wait(until: "Stopping the first chat") { firstStop.isHolding }
                turns.emptyStop = secondStop
                firstStop.open()
                try await turns.wait(until: "Stopping the other chat") { secondStop.isHolding }
                // Cancel all can visit the two chats in either order.
                let earlier = try XCTUnwrap(targets.first { !oracle.isSessionStreaming($0) })
                let query = await oracle.sendMessage("Follow-up", sessionID: earlier, overrideModel: fixture.model)
                let replacement = try XCTUnwrap(query)
                try await turns.wait(until: "The earlier chat is busy again") { turns.isHeld(replacement) }
                secondStop.open()
                await stop.value
                XCTAssertTrue(oracle.streamingSessions.isDisjoint(with: targets), closesTab ? "Tab close" : "Cancel all")
                if oracle.isSessionStreaming(earlier) {
                    await oracle.cancelAIResponse(in: earlier)
                }
                turns.release(replacement)
                turns.release(first.queryID)
                turns.release(second.queryID)
                try await turns.waitUntilHandled(first)
                try await turns.waitUntilHandled(second)
            }
        }

        func testClosingTwoTabsStopsANewChatCreatedWhileTheFirstTabStops() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "close-two-tabs")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let prompts = fixture.window.promptManager
            let other = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Other tab")
            let tabIDs: Set = try [fixture.tabID, XCTUnwrap(other).id]
            var tabByQuery: [UUID: UUID] = [:]
            for tabID in tabIDs {
                let chat = try await oracle.createSession(named: "Original", tabID: tabID, activateInUI: false)
                let turn = try await turns.start("Question", in: chat.id)
                let stream = OracleControlledStream()
                try await turns.submit(turn, to: stream)
                await stream.yield(ChatStreamOutput(text: "Partial", reasoning: nil, tokens: ChatTokenInfo()))
                try await turns.wait(until: "The tab is streaming") {
                    oracle.messagesSnapshot(for: chat.id).last?.content == "Partial"
                }
                tabByQuery[turn.queryID] = tabID
            }

            turns.pauseStop = true
            let close = Task { await prompts.closeComposeTabs(withIDs: tabIDs) }
            try await turns.wait(until: "One tab is stopping") { tabByQuery.keys.contains(where: turns.isHeld) }
            turns.pauseStop = false
            let stopping = try XCTUnwrap(tabByQuery.keys.first(where: turns.isHeld))
            // Resume a pending new_chat request where it uses the tab ID it captured before closure.
            let laterTab = try XCTUnwrap(tabIDs.first { $0 != tabByQuery[stopping] })
            let late = try await oracle.locateOrCreateChat(nil, forceNew: true, tabID: laterTab, activateInUI: false)
            let query = await oracle.sendMessage("New question", sessionID: late, overrideModel: fixture.model)
            let queryID = try XCTUnwrap(query)
            try await turns.wait(until: "The new chat is ready to submit") { turns.isHeld(queryID) }
            turns.release(stopping)
            let report = await close.value
            XCTAssertEqual(report.removedComposeTabIDs, tabIDs)
            XCTAssertFalse(oracle.isSessionStreaming(late), "The new turn outlived its tab")
            turns.release(queryID)
        }

        func testWorkspaceStopKeepsAnotherChatBusyIfItStartsDuringTheWait() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "workspace-stop")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let workspace = fixture.window.workspaceManager
            let first = try await turns.startPartialAnswer("Partial")
            turns.pauseStop = true
            let stop = Task { await workspace.cancelActiveSessions() }
            try await turns.wait(until: "Stop is waiting for the provider") { turns.isHeld(first.queryID) }
            let newID = await oracle.startNewChatSession(name: "Another chat")
            let chatID = try XCTUnwrap(newID)
            let next = try await turns.start("Another question", in: chatID)
            turns.release(first.queryID)
            await stop.value
            XCTAssertTrue(oracle.isSessionStreaming(chatID))
            XCTAssertTrue(workspace.isChatBusy)
            XCTAssertTrue(workspace.tabsWithActiveChat.contains(fixture.tabID))
            await oracle.cancelAIResponse(in: chatID)
            turns.release(next.queryID)
        }

        func testLateStopCannotRewriteCompletedAnswerOrSaveReplacementPlaceholder() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "late-stop")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let answer = "  Answer with indentation"
            let first = try await turns.startPartialAnswer(answer)

            turns.pauseStop = true
            let stop = Task { await oracle.cancelAIResponse(in: fixture.sessionID) }
            try await turns.wait(until: "Stop is waiting for the provider") { turns.isHeld(first.queryID) }
            await fixture.stream.yield(ChatStreamOutput(
                text: "",
                reasoning: nil,
                tokens: ChatTokenInfo(),
                terminalOutcome: .completed
            ))
            await fixture.stream.finish()
            _ = try await turns.outcome(of: first).get()
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let fileURL = try XCTUnwrap(oracle.sessions.first { $0.id == fixture.sessionID }?.fileURL)

            let second = try await turns.start("Second question", in: fixture.sessionID)
            turns.release(first.queryID)
            await stop.value
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let saved = try await oracle.chatData.loadChatSession(from: fileURL)
            XCTAssertEqual(saved.messages.map(\.rawText), ["First question", answer])
            XCTAssertEqual(oracle.finalizedAssistantContent(for: first.queryID, in: fixture.sessionID), answer)
            try await finish(second, in: fixture, turns: turns)
        }

        func testCancelButtonStopsTheCallAtTheClickAndLeavesTheNextSlotAlone() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "cancel-click")
            addTeardownBlock { await fixture.cleanup() }
            let server = fixture.window.mcpServer
            let turns = makeTurnDriver(for: fixture)
            let turn = try await turns.startPartialAnswer("partial", through: MCPWindowToolName.oracleSend)
            var cancelledNext = false
            defer { server.test_clearActiveToolSlot() }

            MCPCancelToolButton(server: server).cancel()
            // A queued button action can only run after this second call takes the slot.
            let next = UUID()
            server.test_setActiveToolSlot(toolName: MCPWindowToolName.oracleSend, connectionID: next) {
                cancelledNext = true
            }

            try await turns.wait(until: "One call received Cancel") {
                cancelledNext || server.test_activeToolExecutionCount(connectionID: fixture.connectionID) == 0
            }
            XCTAssertEqual(server.test_activeToolConnectionID(), next)
            guard !cancelledNext else { return XCTFail("Cancel reached the next call") }
            try await assertToolCancelled(turns.outcome(of: turn), "clicked call")
        }

        func testUserStopEndsTheOracleTurnAndKeepsItsText() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "user-stop")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let agents = fixture.window.agentModeViewModel
            let session = await startAgentRun(fixture.runID, in: fixture)

            for tool in [MCPWindowToolName.oracleSend, MCPWindowToolName.askOracle] {
                let sessionID = try await startChat(named: tool, for: tool, in: fixture)
                let turn = try await turns.startPartialAnswer("partial", in: sessionID, through: tool)
                if tool == MCPWindowToolName.oracleSend {
                    fixture.window.mcpServer.cancelActiveTool()
                } else {
                    let target = agents.makeRunCancelTarget(tabID: fixture.tabID, session: session)
                    await agents.cancelAgentRun(target: target)
                }

                try await assertToolCancelled(turns.outcome(of: turn), tool)
                XCTAssertNil(oracle.activeQueryId(for: sessionID), tool)
                let providerStopped = try await providerStreamIsCancelled(in: fixture)
                XCTAssertTrue(providerStopped, tool)
                let saved = try await savedMessages(of: sessionID, in: fixture)
                XCTAssertEqual(saved.map(\.rawText), ["First question", "partial"], tool)

                // The provider can still deliver output it had already sent. One stream just ends and the
                // other reports completion, because the app records their token counts in different places.
                let completes = tool == MCPWindowToolName.askOracle
                var sawCompletion = false
                _ = oracle.addMessageLifecycleActivityObserver(for: turn.queryID) { event in
                    sawCompletion = sawCompletion || event.kind == .providerStopObserved
                }
                await fixture.stream.yield(ChatStreamOutput(
                    text: " and late",
                    reasoning: nil,
                    tokens: ChatTokenInfo(promptTokens: 1),
                    terminalOutcome: completes ? .completed : nil
                ))
                await fixture.stream.finish()
                if completes {
                    try await turns.wait(until: "The late completion is read") { sawCompletion }
                } else {
                    try await turns.waitUntilHandled(turn)
                }
                let live = oracle.messagesSnapshot(for: sessionID)
                XCTAssertEqual(live.map(\.content), saved.map(\.rawText), tool)
                XCTAssertEqual(live.map(\.promptTokens), saved.map(\.promptTokens), tool)
            }
        }

        func testLostClientLeavesTheTurnRunningAndSavesItsAnswer() async throws {
            enum Loss: CaseIterable {
                case cancelledRequest, closedConnection, failedAgentRun
            }
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "lost-client")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let server = fixture.window.mcpServer
            let session = await startAgentRun(fixture.runID, in: fixture)

            for loss in Loss.allCases {
                let name = "\(loss)"
                let tool = loss == .failedAgentRun ? MCPWindowToolName.askOracle : MCPWindowToolName.oracleSend
                let sessionID = try await startChat(named: name, for: tool, in: fixture)
                let turn = try await turns.startPartialAnswer("partial", in: sessionID, through: tool)
                switch loss {
                case .cancelledRequest:
                    turn.call.cancel()
                case .closedConnection:
                    XCTAssertEqual(server.cancelActiveToolsForConnection(connectionID: fixture.connectionID), 1, name)
                case .failedAgentRun:
                    // A failed run's teardown reaches the call before its connection closes.
                    await fixture.window.agentModeViewModel.claudeCoordinator
                        .cleanupProviderRun(session: session, runID: fixture.runID)
                    XCTAssertEqual(server.test_activeToolExecutionCount(connectionID: fixture.connectionID), 0, name)
                    server.cancelActiveToolsForConnection(connectionID: fixture.connectionID)
                }

                try await assertToolCancelled(turns.outcome(of: turn), name)
                XCTAssertEqual(oracle.activeQueryId(for: sessionID), turn.queryID, name)
                let providerStopped = try await providerStreamIsCancelled(in: fixture)
                XCTAssertFalse(providerStopped, name)

                await oracle.startNewChatSession(name: "Another chat")
                XCTAssertNotEqual(oracle.currentSessionID, sessionID, name)
                await fixture.stream.yield(ChatStreamOutput(
                    text: " and the rest",
                    reasoning: nil,
                    tokens: ChatTokenInfo(),
                    terminalOutcome: .completed
                ))
                await fixture.stream.finish()
                try await turns.wait(until: "\(name): the answer is finished") { !oracle.isSessionStreaming(sessionID) }
                let saved = try await savedMessages(of: sessionID, in: fixture)
                XCTAssertEqual(saved.map(\.rawText), ["First question", "partial and the rest"], name)
            }
        }

        func testStoppedCallThatHasNotSentLeavesTheChatAlone() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "stopped-before-sending")
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            let oracle = fixture.window.oracleViewModel
            let server = fixture.window.mcpServer

            // Stopped before its chat is resolved, and then overtaken by another turn in that chat.
            let starting = OracleTurnGate()
            defer {
                starting.open()
                server.installStageProgressSinkForTesting(nil)
            }
            server.installStageProgressSinkForTesting { _, _, stage, _ in
                if stage == "starting" {
                    await starting.hold()
                }
            }
            let early = try turns.call("Stopped question", in: fixture.sessionID, through: MCPWindowToolName.oracleSend)
            try await turns.wait(until: "The call is about to resolve its chat") { starting.isHolding }
            server.installStageProgressSinkForTesting(nil)
            server.cancelActiveTool()
            let newer = try await turns.start("Newer question", in: fixture.sessionID)
            markControls(of: newer, in: fixture)
            starting.open()
            try await assertToolCancelled(turns.outcome(of: early), "before the chat is resolved")
            assertChat(of: fixture, stillAnswers: newer, after: ["Newer question"])
            try await finish(newer, in: fixture, turns: turns)

            // Stopped at the moment the older turn that it replaces leaves the chat.
            let sessionID = try await startChat(named: "Replaced turn", for: MCPWindowToolName.oracleSend, in: fixture)
            let older = try await turns.startPartialAnswer("partial", in: sessionID)
            let stop = oracle.$streamingSessions
                .first { !$0.contains(sessionID) }
                .sink { _ in server.cancelActiveTool() }
            defer { stop.cancel() }
            let replacement = try turns.call("Stopped question", in: sessionID, through: MCPWindowToolName.oracleSend)
            try await assertToolCancelled(turns.outcome(of: replacement), "while replacing a turn")
            try await assertCancelled(turns.outcome(of: older))
            XCTAssertFalse(oracle.isSessionStreaming(sessionID))
            XCTAssertEqual(oracle.messagesSnapshot(for: sessionID).map(\.content), ["First question", "partial"])
        }

        func testDelayedAgentCancelLeavesTheNextRunsOracleRunning() async throws {
            for wait in CancelWait.allCases {
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "delayed-agent-cancel-\(wait)")
                addTeardownBlock { await fixture.cleanup() }
                let turns = makeTurnDriver(for: fixture)
                let window = fixture.window
                let agents = window.agentModeViewModel
                let agentSessionID = UUID()
                let session = await agents.ensureSessionReady(tabID: fixture.tabID)
                _ = agents.test_installPersistentSessionBinding(sessionID: agentSessionID, on: session)
                await startAgentRun(fixture.runID, in: fixture)
                let first = session.beginRunAttempt(source: "first")
                _ = try await agents.mcpActivateControlContext(
                    forTabID: fixture.tabID,
                    sessionID: agentSessionID,
                    originatingConnectionID: nil
                )

                let cancellation = OracleTurnGate()
                defer { cancellation.open() }
                let cancel = cancelAgent(in: window, sessionID: agentSessionID, gate: cancellation, heldAt: wait)
                try await turns.wait(until: "The cancel of the first run is held at \(wait)") { cancellation.isHolding }

                XCTAssertTrue(session.endRunAttempt(ifCurrent: first, source: "completed"))
                session.runState = .completed
                session.beginRunAttempt(source: "follow-up")
                session.runState = .running
                let turn = try await turns.start("Question of the next run", in: fixture.sessionID, through: MCPWindowToolName.oracleSend)
                cancellation.open()

                let reply = try await turns.outcome(of: cancel).get()
                XCTAssertEqual(reply.objectValue?["status"]?.stringValue, "running", "\(wait)")
                XCTAssertEqual(reply.objectValue?["status_text"]?.stringValue, AgentRunMCPToolService.cancelLeftLaterWork, "\(wait)")
                let shown = ToolOutputFormatter.formatAgentRun(args: ["op": .string("cancel")], value: reply)
                XCTAssertTrue(String(describing: shown).contains(AgentRunMCPToolService.cancelLeftLaterWork), "\(wait): \(shown)")
                guard session.runState == .running else { return XCTFail("The delayed stop ended the follow-up: \(wait)") }
                try await finish(turn, in: fixture, turns: turns)
            }
        }

        func testAgentCancelDuringStartupStopsOnlyTheAcceptedStart() async throws {
            enum Start: CaseIterable {
                case queued, betweenProcesses, dispatching
            }

            for (start, wait) in Start.allCases.flatMap({ start in [CancelWait.caller, .snapshot].map { (start, $0) } }) {
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "cancel-\(start)-\(wait)")
                addTeardownBlock { await fixture.cleanup() }
                let agents = fixture.window.agentModeViewModel
                let session = await agents.ensureSessionReady(tabID: fixture.tabID)
                let sessionID = UUID()
                _ = agents.test_installPersistentSessionBinding(sessionID: sessionID, on: session)
                session.selectedAgent = .openCode
                try await agents.mcpActivateControlContext(
                    forTabID: fixture.tabID,
                    sessionID: sessionID,
                    originatingConnectionID: nil,
                    startPending: true
                )
                let ticket = try XCTUnwrap(session.admitStartIfFree(submissionID: nil))
                if start != .queued {
                    ticket.markDispatching()
                    session.beginRunAttempt(source: "acp")
                    session.runState = .running
                    XCTAssertEqual(session.runID, ticket.reservedRunID)
                    if start == .betweenProcesses {
                        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                    }
                }

                let metadata = OracleTurnGate()
                defer { metadata.open() }
                let cancel = cancelAgent(in: fixture.window, sessionID: sessionID, gate: metadata, heldAt: wait)
                guard await MCPWindowTestSupport.waitUntil({
                    metadata.isHolding || session.runState == .cancelled
                }) else { return XCTFail("The stop never reached \(wait) for \(start)") }

                if start == .dispatching {
                    // ACP can install its fresh process ID while the stop waits.
                    if metadata.isHolding {
                        session.installRunID(UUID())
                    }
                    metadata.open()
                    _ = try await cancel.value
                    XCTAssertEqual(ticket.phase, .cancelled, "\(wait)")
                    XCTAssertEqual(session.runState, .cancelled, "\(wait)")
                } else {
                    // Finish withdrawing the first start, then admit a replacement in its tab.
                    if ticket.isUnresolved {
                        await agents.cancelAgentRun(tabID: fixture.tabID)
                    }
                    let next = try XCTUnwrap(session.admitStartIfFree(submissionID: nil))
                    next.markDispatching()
                    let replacement = session.beginRunAttempt(source: "replacement")
                    session.runState = .running
                    metadata.open()
                    _ = try await cancel.value
                    XCTAssertEqual(session.activeRunAttemptID, replacement.attemptID, "\(start), \(wait)")
                    XCTAssertEqual(session.runState, .running, "\(start), \(wait)")
                }
            }
        }

        /// A cancel stops the run, start or pending follow-up that the session had when the call arrived, also when that
        /// start or follow-up has become its run meanwhile. It leaves other work alone, and its answer says so.
        func testAgentCancelStopsOnlyWhatTheSessionHadWhenItArrived() async throws {
            enum Found: CaseIterable {
                case start, ownedStart, queuedMessage, followUp, run, runWithAQueuedMessage, nothing
            }
            enum Change {
                case none, itsRun, itsRunAndAnotherOne, anotherRun, queuedStart, raisedAgain, anotherOwner, newProcess
                case activatedAgain, boundAgain, ended
            }
            let left = AgentRunMCPToolService.cancelLeftLaterWork
            let nothing = AgentRunMCPToolService.cancelStoppedNothing
            // Without a note, the cancel stops what it found.
            let cases: [(found: Found, change: Change, wait: CancelWait, note: String?)] = [
                (.start, .itsRun, .snapshot, nil), (.start, .itsRunAndAnotherOne, .snapshot, left), (.start, .boundAgain, .snapshot, left),
                (.ownedStart, .itsRun, .snapshot, nil), (.ownedStart, .itsRunAndAnotherOne, .snapshot, left),
                (.ownedStart, .none, .snapshot, nil), (.ownedStart, .anotherOwner, .snapshot, left),
                (.run, .newProcess, .heartbeat, nil),
                (.queuedMessage, .itsRun, .snapshot, nil), (.queuedMessage, .anotherRun, .snapshot, left),
                (.followUp, .none, .snapshot, nil), (.followUp, .anotherRun, .snapshot, left), (.followUp, .raisedAgain, .snapshot, left),
                (.run, .activatedAgain, .snapshot, left), (.run, .activatedAgain, .heartbeat, left), (.run, .ended, .snapshot, nothing),
                (.runWithAQueuedMessage, .queuedStart, .snapshot, left),
                // The state of an idle session is a stored result, which a cancel reads without asking for the live one.
                (.nothing, .anotherRun, .caller, left)
            ]
            for (index, (found, change, wait, note)) in cases.enumerated() {
                let label = "\(found), then \(change), at \(wait)"
                let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "cancel-case-\(index)")
                addTeardownBlock { await fixture.cleanup() }
                let agents = fixture.window.agentModeViewModel
                let session = await agents.ensureSessionReady(tabID: fixture.tabID)
                let sessionID = UUID()
                _ = agents.test_installPersistentSessionBinding(sessionID: sessionID, on: session)
                session.selectedAgent = .openCode
                @MainActor
                func activate(startPending: Bool, owner: UUID? = nil) async throws {
                    _ = try await agents.mcpActivateControlContext(
                        forTabID: fixture.tabID, sessionID: sessionID, originatingConnectionID: nil,
                        startPending: startPending, pendingStartOwner: owner
                    )
                }
                @MainActor
                func begin(_ ticket: AgentRunStartupTicket?) -> AgentRunOwnership {
                    ticket?.markDispatching()
                    if session.runID == nil {
                        session.installRunID(ticket?.reservedRunID ?? UUID())
                    }
                    let run = session.beginRunAttempt(source: label)
                    session.runState = .running
                    session.mcpFollowUpRunPending = false
                    ticket?.resolve(.accepted)
                    return run
                }

                // An idle session without a pending start stores a result, so a run is pending before it begins.
                try await activate(startPending: found != .nothing, owner: found == .ownedStart ? UUID() : nil)
                let messageID = UUID()
                if found == .queuedMessage || found == .runWithAQueuedMessage {
                    session.startupTestQueueFollowUp("Next task", itemID: messageID)
                }
                var ticket = found == .start ? try XCTUnwrap(session.admitStartIfFree(submissionID: nil)) : nil
                let first = found == .run || found == .runWithAQueuedMessage ? begin(nil) : nil

                let gate = OracleTurnGate()
                defer { gate.open() }
                let cancel = cancelAgent(in: fixture.window, sessionID: sessionID, gate: gate, heldAt: wait)
                guard await MCPWindowTestSupport.waitUntil({ gate.isHolding }) else {
                    return XCTFail("The cancel never waited: \(label)")
                }

                switch change {
                case .none:
                    break
                case .itsRun, .itsRunAndAnotherOne:
                    if found == .ownedStart {
                        ticket = try XCTUnwrap(session.installStartupTicketIfAbsent(), label)
                    } else if found == .queuedMessage {
                        ticket = try XCTUnwrap(session.admitStartIfFree(submissionID: messageID), label)
                    }
                    let run = begin(ticket)
                    if change == .itsRunAndAnotherOne {
                        XCTAssertTrue(session.endRunAttempt(ifCurrent: run, source: "completed"), label)
                        _ = begin(nil)
                    }
                case .anotherRun:
                    _ = begin(nil)
                case .queuedStart, .ended:
                    XCTAssertTrue(try session.endRunAttempt(ifCurrent: XCTUnwrap(first), source: "completed"), label)
                    session.runState = .completed
                    if change == .queuedStart {
                        ticket = try XCTUnwrap(session.admitStartIfFree(submissionID: messageID), label)
                    }
                case .raisedAgain:
                    session.mcpFollowUpRunPending = false
                    session.mcpFollowUpRunPending = true
                case .anotherOwner:
                    session.mcpPendingStartOwner = UUID()
                case .newProcess:
                    session.installRunID(UUID())
                case .activatedAgain:
                    try await activate(startPending: false)
                case .boundAgain:
                    let transition = session.beginPersistentBindingTransition()
                    session.finishPersistentBindingTransition(generation: transition)
                }
                gate.open()

                let reply = try await cancel.value
                let shown = String(describing: ToolOutputFormatter.formatAgentRun(args: ["op": .string("cancel")], value: reply))
                for text in [left, nothing] {
                    XCTAssertEqual(reply.objectValue?["status_text"]?.stringValue == text, note == text, "\(label): \(reply)")
                    XCTAssertEqual(shown.contains(text), note == text, "\(label): \(shown)")
                }
                let goesOn = session.runState.isActive || session.mcpFollowUpRunPending || session.hasPendingStartup
                XCTAssertEqual(goesOn, note == left, label)
            }
        }

        /// A session without a live handle gets the expired-handle error, also when a steer takes it up during the call.
        func testAgentCancelWithoutALiveHandleStopsNothing() async throws {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: "cancel-without-a-handle")
            addTeardownBlock { await fixture.cleanup() }
            let agents = fixture.window.agentModeViewModel
            let session = await agents.ensureSessionReady(tabID: fixture.tabID)
            let sessionID = UUID()
            _ = agents.test_installPersistentSessionBinding(sessionID: sessionID, on: session)

            let gate = OracleTurnGate()
            defer { gate.open() }
            let cancel = cancelAgent(in: fixture.window, sessionID: sessionID, gate: gate)
            guard await MCPWindowTestSupport.waitUntil({ gate.isHolding }) else {
                return XCTFail("The cancel never waited for its caller")
            }
            _ = try await agents.mcpActivateControlContext(
                forTabID: fixture.tabID, sessionID: sessionID, originatingConnectionID: nil
            )
            let run = session.beginRunAttempt(source: "steer")
            session.runState = .running
            gate.open()

            do {
                let reply = try await cancel.value
                XCTFail("Expected the expired-handle error: \(reply)")
            } catch {
                XCTAssertTrue(String(describing: error).contains("handle has expired"), "\(error)")
            }
            XCTAssertEqual(session.activeRunAttemptID, run.attemptID)
            XCTAssertEqual(session.runState, .running)
        }

        /// The waits of a cancel: for the caller, for the session's state, and for the progress messages.
        private enum CancelWait: CaseIterable {
            case caller, snapshot, heartbeat
        }

        private func cancelAgent(
            in window: WindowState, sessionID: UUID, gate: OracleTurnGate, heldAt wait: CancelWait = .caller
        ) -> Task<Value, Error> {
            var service = AgentRunMCPToolService(
                toolName: MCPWindowToolName.agentRun,
                captureRequestMetadata: {
                    if wait == .caller {
                        await gate.hold()
                    }
                    return .init(connectionID: nil, clientName: nil, windowID: window.windowID)
                },
                requireTargetWindow: { window },
                resolveRequestedTabID: { _ in nil },
                resolveSpawnParentSourceTabID: { _ in nil },
                callingAgent: { _ in nil },
                withHeartbeat: { _, _, _, _, operation in
                    if wait == .heartbeat {
                        await gate.hold()
                    }
                    return try await operation()
                },
                startRun: { _, _, _, _, _, _, _, _, _, _, _ in
                    throw MCPError.internalError("A cancel must not start a run")
                }
            )
            service.currentSnapshotProvider = { _, _ in
                if wait == .snapshot {
                    await gate.hold()
                }
                return nil
            }
            return Task { @MainActor [service] in
                try await service.execute(args: [
                    "op": .string("cancel"),
                    "session_id": .string(sessionID.uuidString)
                ])
            }
        }

        /// Shows a run with `runID` as active in the fixture's tab. The fixture's connection belongs to
        /// the run that has the fixture's run ID.
        @discardableResult
        private func startAgentRun(
            _ runID: UUID,
            in fixture: MCPOracleCompletionPolicyFixture
        ) async -> AgentModeViewModel.TabSession {
            let session = await fixture.window.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
            session.installRunID(runID)
            session.runState = .running
            return session
        }

        /// Starts another run of the agent session and makes it the caller. In the app, a new run has a new connection. Here it
        /// takes over the earlier run's.
        @discardableResult
        private func startNextRun(in fixture: MCPOracleCompletionPolicyFixture) async -> UUID {
            let runID = UUID()
            fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID]?.runID = runID
            fixture.window.mcpServer.connectionIDToRunID[fixture.connectionID] = runID
            await startAgentRun(runID, in: fixture)
            return runID
        }

        /// A saved chat of an agent session with one answer. The window's list has it loaded, without its messages, or not at all.
        private func addSavedChat(
            _ answer: String, id: UUID = UUID(), ownedBy sessionID: UUID, runID: UUID, shortID: String? = nil,
            group: OracleGroupMembership? = nil, isListed: Bool = true, isLoaded: Bool = true,
            in fixture: MCPOracleCompletionPolicyFixture
        ) async throws -> ChatSession {
            let oracle = fixture.window.oracleViewModel
            var chat = ChatSession(
                id: id, workspaceID: fixture.workspaceID, composeTabID: fixture.tabID, agentModeSessionID: sessionID,
                agentModeRunID: runID, messages: [StoredMessage(isUser: false, rawText: answer, sequenceIndex: 0)], shortID: shortID,
                oracleGroup: group
            )
            chat.fileURL = try await oracle.autosaveSession(chat)
            if isListed {
                oracle.sessions.append(isLoaded ? chat : chat.listStub())
            }
            return chat
        }

        /// Shows another chat and saves the one that was shown. That one is then only listed, but its messages stay in memory.
        private func leave(_ chatID: UUID, in fixture: MCPOracleCompletionPolicyFixture) async {
            let oracle = fixture.window.oracleViewModel
            await oracle.switchToSession(fixture.sessionID, setActiveForTab: false)
            oracle.autosaveChatHistory(for: chatID)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            XCTAssertEqual(oracle.sessions.first { $0.id == chatID }?.isListStub, true)
            XCTAssertFalse(oracle.messagesSnapshot(for: chatID).isEmpty)
        }

        private static func answers(in log: Value) -> [String]? {
            log.objectValue?["messages"]?.arrayValue?.compactMap { $0.objectValue?["text"]?.stringValue }
        }

        /// Opens a chat that `tool` can continue. `ask_oracle` needs one that its own agent session and
        /// run own, and `oracle_send` needs one without an owner.
        private func startChat(
            named name: String,
            for tool: String,
            in fixture: MCPOracleCompletionPolicyFixture
        ) async throws -> UUID {
            let session = await fixture.window.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
            let isOwned = tool == MCPWindowToolName.askOracle
            let chatID = await fixture.window.oracleViewModel.startNewChatSession(
                name: name,
                agentModeSessionID: isOwned ? session.activeAgentSessionID : nil,
                agentModeRunID: isOwned ? fixture.runID : nil
            )
            return try XCTUnwrap(chatID, name)
        }

        private func providerStreamIsCancelled(in fixture: MCPOracleCompletionPolicyFixture) async throws -> Bool {
            let openedStreamID = await fixture.stream.streamID
            let streamID = try XCTUnwrap(openedStreamID)
            return await fixture.window.oracleViewModel.aiQueriesService.isStreamCancelledForTesting(streamID)
        }

        /// Runs the action once a fork is in the list. Its messages are already in memory by then.
        private func whenAForkAppears(in oracle: OracleViewModel, _ action: @escaping @MainActor () async -> Void) -> AnyCancellable {
            oracle.$sessions.first { $0.contains { $0.name.hasSuffix("(Forked)") } }.sink { _ in
                Task { @MainActor in await action() }
            }
        }

        /// Opens a chat that was last saved long ago.
        private func openOldChat(
            in fixture: MCPOracleCompletionPolicyFixture, agentID: UUID? = nil, runID: UUID? = nil
        ) async throws -> ChatSession {
            let oracle = fixture.window.oracleViewModel
            let prompts = fixture.window.promptManager
            let asked = Date(timeIntervalSinceReferenceDate: 1000)
            // The chat has the window's model and preset, so that only its messages can make it count as changed.
            // Chats from a headless run store an empty list of paths.
            var chat = ChatSession(
                workspaceID: fixture.workspaceID,
                composeTabID: fixture.tabID,
                agentModeSessionID: agentID,
                agentModeRunID: runID,
                savedAt: asked,
                messages: [
                    StoredMessage(isUser: true, rawText: "Question", timestamp: asked, sequenceIndex: 0, allowedFilePaths: []),
                    StoredMessage(isUser: false, rawText: "Answer", timestamp: asked + 60, sequenceIndex: 1, allowedFilePaths: [])
                ],
                preferredAIModel: prompts.preferredModel,
                selectedChatPresetID: prompts.selectedChatPresetID
            )
            let file = try await oracle.autosaveSession(chat)
            chat.fileURL = file
            oracle.sessions.append(chat.listStub())
            await oracle.switchToSession(chat.id)
            XCTAssertEqual(oracle.messages.map(\.content), ["Question", "Answer"])
            return chat
        }

        /// Changes a message, saves its chat and waits for the save.
        private func change(_ message: StoredMessage, of chat: ChatSession, in fixture: MCPOracleCompletionPolicyFixture) async {
            let oracle = fixture.window.oracleViewModel
            oracle.updateMessage(withId: message.id) { $0.updateContent("New text") }
            oracle.autosaveChatHistory(for: chat.id)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
        }

        /// The chat that the agent's next question goes to if it names none.
        private func nextQuestionsChat(
            in fixture: MCPOracleCompletionPolicyFixture, agentID: UUID, runID: UUID
        ) async throws -> UUID? {
            try await fixture.window.oracleViewModel.oracleContinuation(
                nil, tabID: fixture.tabID, activateInUI: false, agentModeSessionID: agentID, agentModeRunID: runID,
                runIsCurrent: { true }
            )?.id
        }

        /// Holds the queue that writes the chat files until the semaphore is signalled, for ten seconds at most.
        private func holdFileSaves(in fixture: MCPOracleCompletionPolicyFixture) async throws -> DispatchSemaphore {
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let resume = DispatchSemaphore(value: 0)
            let holding = expectation(description: "The file queue is held")
            Task {
                _ = try? await ChatDataService().saveChatSession(ChatSession(), for: workspace, currentWorkspace: {
                    holding.fulfill()
                    _ = resume.wait(timeout: .now() + 10)
                    throw CocoaError(.userCancelled)
                })
            }
            await fulfillment(of: [holding], timeout: 10)
            return resume
        }

        /// Waits ten seconds at most. The save that writes the file can't report back to the chat meanwhile.
        private func blockMainThread(untilContentsChangeOf file: URL, from original: Data) throws {
            let deadline = Date() + 10
            while try Data(contentsOf: file) == original, Date() < deadline {
                usleep(1000)
            }
            XCTAssertNotEqual(try Data(contentsOf: file), original, "The save wrote nothing")
        }

        private func openBlankTab(in fixture: MCPOracleCompletionPolicyFixture) async throws {
            let prompts = fixture.window.promptManager
            let tab = await prompts.createBackgroundComposeTab(strategy: .blank, name: "Blank")
            try await prompts.switchComposeTab(XCTUnwrap(tab).id)
            await fixture.window.oracleViewModel.ensureActiveSessionForCurrentTab()
            await fixture.window.oracleViewModel.drainTrackedAutosaves(for: fixture.workspaceID)
        }

        private func savedMessages(
            of sessionID: UUID,
            in fixture: MCPOracleCompletionPolicyFixture
        ) async throws -> [StoredMessage] {
            let oracle = fixture.window.oracleViewModel
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let fileURL = try XCTUnwrap(oracle.sessions.first { $0.id == sessionID }?.fileURL, "The chat was not saved")
            return try await oracle.chatData.loadChatSession(from: fileURL).messages
        }

        private func startDuringDeletion(
            in fixture: MCPOracleCompletionPolicyFixture,
            turns: OracleTurnDriver
        ) async throws -> (OracleTurn, URL) {
            let oracle = fixture.window.oracleViewModel
            let first = try await turns.start("First question", in: fixture.sessionID)
            try await finish(first, in: fixture, turns: turns)
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            let chat = try XCTUnwrap(oracle.sessions.first { $0.id == fixture.sessionID })
            let fileURL = try XCTUnwrap(chat.fileURL)

            Task { await oracle.deleteSession(chat) }
            try await turns.wait(until: "The chat's file is deleted") { turns.isHeld(chat.id) }
            let late = try await turns.start("Late question", in: chat.id)
            return (late, fileURL)
        }

        private static let replacementChunks = ["The replacement ", "answers in full."]

        /// A window whose Oracles answer at once when the tool asks them. `ask_oracle` needs an agent's run.
        private func makeAnsweringOracles(for tool: String) async throws -> (MCPOracleCompletionPolicyFixture, OracleTurnDriver) {
            let fixture = try await MCPOracleCompletionPolicyFixture.make(name: tool)
            addTeardownBlock { await fixture.cleanup() }
            let turns = makeTurnDriver(for: fixture)
            if tool == MCPWindowToolName.askOracle {
                let agents = fixture.window.agentModeViewModel
                let owner = UUID()
                let session = await agents.ensureSessionReady(tabID: fixture.tabID)
                _ = agents.test_installPersistentSessionBinding(sessionID: owner, on: session)
                fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID]?.activeAgentSessionID = owner
                await startAgentRun(fixture.runID, in: fixture)
            }
            let oracle = fixture.window.oracleViewModel
            oracle.setOracleTurnObserverForTesting(nil)
            oracle.setOraclePostPackagingTransportOverrideForTesting { [submissions = turns.submissions] message, model in
                submissions.messages.append(message)
                submissions.models.append(model.rawValue)
                let stream = OracleControlledStream()
                let opened = await stream.makeStream()
                await stream.yield(ChatStreamOutput(text: "Answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                await stream.finish()
                return opened
            }
            return (fixture, turns)
        }

        private func makeTurnDriver(for fixture: MCPOracleCompletionPolicyFixture) -> OracleTurnDriver {
            let driver = OracleTurnDriver(fixture: fixture)
            // Runs before the fixture's cleanup, so a failed test leaves no turn held and no caller waiting.
            addTeardownBlock { await driver.shutDown() }
            return driver
        }

        private func markControls(of turn: OracleTurn, in fixture: MCPOracleCompletionPolicyFixture) {
            fixture.window.oracleViewModel.setMCPSessionUIState(
                .init(modelInfo: turn.queryID.uuidString, overrideModelName: nil, overrideChatPresetName: nil),
                for: fixture.sessionID
            )
        }

        private func assertCancelled(_ outcome: Result<Value, Error>, line: UInt = #line) {
            XCTAssertThrowsError(try outcome.get(), line: line) { error in
                XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)", line: line)
            }
        }

        /// A window tool reports its own error when its call is cancelled.
        private func assertToolCancelled(_ outcome: Result<Value, Error>, _ message: String, line: UInt = #line) {
            XCTAssertThrowsError(try outcome.get(), message, line: line) { error in
                XCTAssertTrue(error is MCPToolExecutionCancelledError, "\(message): \(error)", line: line)
            }
        }

        /// Checks the chat a stale callback must leave alone: `turn` is active and displayed, its
        /// controls are in place and its empty placeholder is the only assistant message.
        private func assertChat(
            of fixture: MCPOracleCompletionPolicyFixture,
            stillAnswers turn: OracleTurn,
            after questions: [String],
            line: UInt = #line
        ) {
            let oracle = fixture.window.oracleViewModel
            XCTAssertEqual(oracle.activeQueryId(for: fixture.sessionID), turn.queryID, "active turn", line: line)
            XCTAssertEqual(oracle.currentQueryId, turn.queryID, "displayed turn", line: line)
            XCTAssertTrue(oracle.isSessionStreaming(fixture.sessionID), "chat is busy", line: line)
            XCTAssertTrue(fixture.window.workspaceManager.isChatBusy, "workspace is busy", line: line)
            XCTAssertEqual(oracle.mcpModelInfo, turn.queryID.uuidString, "model controls", line: line)
            let messages = oracle.messagesSnapshot(for: fixture.sessionID)
            XCTAssertEqual(messages.map(\.content), questions + [""], "transcript", line: line)
            XCTAssertEqual(messages.filter { !$0.isUser }.map(\.id), [turn.queryID], "placeholders", line: line)
        }

        /// Streams a complete answer to `turn` and checks that its caller and the chat both receive it.
        private func finish(
            _ turn: OracleTurn,
            in fixture: MCPOracleCompletionPolicyFixture,
            turns: OracleTurnDriver
        ) async throws {
            let oracle = fixture.window.oracleViewModel
            let shortID = try XCTUnwrap(oracle.sessions.first { $0.id == fixture.sessionID }?.shortID)
            try await turns.submit(turn, to: fixture.stream)
            for chunk in Self.replacementChunks {
                await fixture.stream.yield(ChatStreamOutput(text: chunk, reasoning: nil, tokens: ChatTokenInfo()))
            }
            await fixture.stream.yield(ChatStreamOutput(
                text: "",
                reasoning: nil,
                tokens: ChatTokenInfo(),
                terminalOutcome: .completed
            ))
            await fixture.stream.finish()
            guard case let .object(reply) = try await turns.outcome(of: turn).get() else {
                return XCTFail("Expected object reply")
            }
            let answer = Self.replacementChunks.joined()
            XCTAssertEqual(reply["response"]?.stringValue, answer)
            XCTAssertEqual(reply["chat_id"]?.stringValue, shortID)
            XCTAssertEqual(reply["context_id"]?.stringValue, fixture.tabID.uuidString)
            XCTAssertEqual(oracle.finalizedAssistantContent(for: turn.queryID, in: fixture.sessionID), answer)
            XCTAssertFalse(oracle.isSessionStreaming(fixture.sessionID))
            XCTAssertFalse(fixture.window.workspaceManager.isChatBusy)
        }
    }

    @MainActor
    private final class TransportSubmissions {
        var messages: [AIMessage] = []
        var models: [String] = []
    }

    private struct UnexpectedTransportSubmission: Error {}

    private struct LateTransportFailure: Error {}

    private struct OracleTurnTimeout: Error {
        let description: String
    }

    private struct OracleTurn {
        let queryID: UUID
        let call: Task<Value, Error>
    }

    /// Suspends the task that enters until the test opens it.
    @MainActor
    private final class OracleTurnGate {
        private var heldTask: CheckedContinuation<Void, Never>?
        private var isOpen = false

        var isHolding: Bool {
            heldTask != nil
        }

        func hold() async {
            guard !isOpen else { return }
            await withCheckedContinuation { heldTask = $0 }
        }

        func open() {
            isOpen = true
            heldTask?.resume()
            heldTask = nil
        }
    }

    /// Asks questions through `oracle_send` and holds every turn once its prompt is packaged, so a
    /// test decides when each turn reaches the provider and how the provider responds. It also holds a
    /// chat's deletion once the chat's file is gone.
    @MainActor
    private final class OracleTurnDriver {
        static let timeout: TimeInterval = 30

        let submissions = TransportSubmissions()
        var pauseStop = false
        var emptyStop: OracleTurnGate?
        private let fixture: MCPOracleCompletionPolicyFixture
        /// Keyed by the query ID of a held turn or the session ID of a held deletion.
        private var gates: [UUID: OracleTurnGate] = [:]
        private var transportGates: [OracleTurnGate] = []
        private var streams: [OracleControlledStream] = []
        private var calls: [Task<Value, Error>] = []
        private var groupCalls: [Task<OracleViewModel.OracleGroupTurn, Error>] = []
        private var handledQueryIDs: Set<UUID> = []

        private var oracle: OracleViewModel {
            fixture.window.oracleViewModel
        }

        init(fixture: MCPOracleCompletionPolicyFixture) {
            self.fixture = fixture
            rejectSubmissions()
            oracle.setOracleTurnObserverForTesting { [weak self] id, checkpoint in
                switch checkpoint {
                case .groupMemberLoaded:
                    return
                case .emptyCancellationPublished:
                    let gate = self?.emptyStop
                    self?.emptyStop = nil
                    await gate?.hold()
                case .providerStopReturned where self?.pauseStop != true:
                    return
                case .promptPackaged, .chatFileDeleted, .providerStopReturned:
                    let gate = OracleTurnGate()
                    self?.gates[id] = gate
                    await gate.hold()
                case .completionHandlerReturned:
                    self?.handledQueryIDs.insert(id)
                }
            }
        }

        func rejectSubmissions() {
            oracle.setOraclePostPackagingTransportOverrideForTesting { [submissions] message, _ in
                submissions.messages.append(message)
                throw UnexpectedTransportSubmission()
            }
        }

        func startedGroup() async throws -> OracleGroupMembership {
            try await wait(until: "A group starts") { [self] in
                oracle.sessions.contains { $0.oracleGroup != nil } || !gates.isEmpty
            }
            return try XCTUnwrap(oracle.sessions.compactMap(\.oracleGroup).first)
        }

        func newGroup(_ count: Int = 2, name: String? = "Plan", models: [String]? = nil) async -> OracleGroupMembership {
            await oracle.createOracleGroupChats(
                modelRaws: models ?? Array(repeating: fixture.model.rawValue, count: count),
                name: name, tabContext: nil, activateInUI: true
            )
        }

        func savedGroup() async -> OracleGroupMembership {
            let group = await newGroup()
            for member in group.members {
                oracle.autosaveChatHistory(for: member.chatID, force: true)
            }
            await oracle.drainTrackedAutosaves(for: fixture.workspaceID)
            oracle.releaseOracleGroup(group)
            return group
        }

        func run(
            _ group: OracleGroupMembership,
            question: String = "Question",
            lateRegistration: OracleTurnGate? = nil,
            beforeLast: OracleTurnGate? = nil
        ) -> Task<OracleViewModel.OracleGroupTurn, Error> {
            let task = Task { @MainActor [oracle] in
                try await oracle.runOracleGroup(membership: group, turnID: UUID()) { member, started in
                    let last = member == group.members.last
                    if last {
                        await beforeLast?.hold()
                    }
                    return try await oracle.executeOracleLane(
                        member, args: ["message": .string(question)], completionPolicy: .contextBuilderStrict, tabContext: nil
                    ) { id in
                        if last {
                            await lateRegistration?.hold()
                        }
                        await started(id)
                    }
                }
            }
            groupCalls.append(task)
            return task
        }

        func packaged(_ chatID: UUID) async throws -> UUID {
            try await wait(until: "The lane packaged its prompt") { [self] in
                guard let id = oracle.activeQueryId(for: chatID) else { return false }
                return isHeld(id)
            }
            return try XCTUnwrap(oracle.activeQueryId(for: chatID))
        }

        @discardableResult
        func answer(
            _ chatID: UUID,
            _ text: String,
            terminal: ChatStreamTerminalOutcome? = .completed
        ) async throws -> OracleControlledStream {
            let id = try await packaged(chatID)
            let stream = OracleControlledStream()
            try await submit(id, to: stream)
            await stream.yield(ChatStreamOutput(text: text, reasoning: nil, tokens: ChatTokenInfo()))
            try await wait(until: "The lane shows its answer") { [self] in
                oracle.messagesSnapshot(for: chatID).last?.content == text
            }
            if let terminal {
                await stream.yield(ChatStreamOutput(text: "", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: terminal))
                await stream.finish()
                try await wait(until: "The lane finished its answer") { [self] in oracle.activeQueryId(for: chatID) != id }
            }
            return stream
        }

        func readChat(_ id: UUID) async throws -> ChatSession {
            let url = try XCTUnwrap(oracle.sessions.first { $0.id == id }?.fileURL)
            return try await oracle.chatData.loadChatSession(from: url)
        }

        /// Asks a question. `tool` names a window tool to call as a client does, so that the server lists
        /// the call and can cancel it. Without it, the call goes straight to `oracle_send`'s service.
        func call(_ question: String, in sessionID: UUID, through tool: String?) throws -> Task<Value, Error> {
            let chatID = try XCTUnwrap(oracle.sessions.first { $0.id == sessionID }?.shortID)
            let arguments: [String: Value] = [
                "message": .string(question),
                "mode": .string("chat"),
                "chat_id": .string(chatID)
            ]
            return call(arguments, through: tool)
        }

        func call(_ arguments: [String: Value], through tool: String? = MCPWindowToolName.oracleSend) -> Task<Value, Error> {
            let call = Task { @MainActor [fixture] in
                try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
                    if let tool {
                        let tools = await fixture.window.mcpServer.windowMCPTools
                        let windowTool = try XCTUnwrap(tools.first { $0.name == tool }, "\(tool) is not a window tool")
                        return try await windowTool(arguments)
                    }
                    return try await fixture.window.mcpServer.executeOracleSendForTesting(args: arguments)
                }
            }
            calls.append(call)
            return call
        }

        /// Asks a question and returns the ID of the chat that answered.
        func ask(
            _ question: String, in chatID: String? = nil, isNewChat: Bool = false, through tool: String = MCPWindowToolName.askOracle
        ) async throws -> String {
            var arguments: [String: Value] = ["message": .string(question)]
            arguments["chat_id"] = chatID.map(Value.string)
            if isNewChat {
                arguments["new_chat"] = .bool(true)
            }
            let reply = try await outcome(of: call(arguments, through: tool)).get()
            return try XCTUnwrap(reply.objectValue?["chat_id"]?.stringValue, question)
        }

        /// Returns once the turn is held after packaging and its caller is waiting for the answer.
        func start(
            _ question: String,
            in sessionID: UUID,
            through tool: String? = nil
        ) async throws -> OracleTurn {
            let replacedQueryID = oracle.activeQueryId(for: sessionID)
            let call = try call(question, in: sessionID, through: tool)
            try await wait(until: "\(question) is packaged and its caller is waiting") { [self] in
                guard let queryID = oracle.activeQueryId(for: sessionID),
                      queryID != replacedQueryID,
                      isHeld(queryID)
                else { return false }
                return await oracle.hasFinalisationWaiterForTesting(for: queryID)
            }
            return try OracleTurn(queryID: XCTUnwrap(oracle.activeQueryId(for: sessionID)), call: call)
        }

        func startPartialAnswer(
            _ answer: String,
            in chatID: UUID? = nil,
            through tool: String? = nil
        ) async throws -> OracleTurn {
            let sessionID = chatID ?? fixture.sessionID
            let turn = try await start("First question", in: sessionID, through: tool)
            try await submit(turn, to: fixture.stream)
            await fixture.stream.yield(ChatStreamOutput(text: answer, reasoning: nil, tokens: ChatTokenInfo()))
            try await wait(until: "The first answer is visible") { [self] in
                oracle.messagesSnapshot(for: sessionID).last?.content == answer
            }
            return turn
        }

        func stopChats(closingTab: Bool) async {
            if closingTab {
                _ = await fixture.window.promptManager.closeComposeTab(fixture.tabID)
            } else {
                await oracle.cancelAllActiveSessionStreams()
            }
        }

        func isHeld(_ id: UUID) -> Bool {
            gates[id]?.isHolding == true
        }

        func release(_ id: UUID) {
            gates[id]?.open()
        }

        /// Releases the turn and returns once the provider has opened `stream` for it.
        func submit(_ turn: OracleTurn, to stream: OracleControlledStream) async throws {
            try await submit(turn.queryID, to: stream)
        }

        private func submit(_ queryID: UUID, to stream: OracleControlledStream) async throws {
            streams.append(stream)
            let earlierSubmissions = submissions.messages.count
            oracle.setOraclePostPackagingTransportOverrideForTesting { [submissions] message, _ in
                let opened = await stream.makeStream()
                submissions.messages.append(message)
                return opened
            }
            release(queryID)
            try await wait(until: "The provider opened the stream") { [submissions] in
                submissions.messages.count > earlierSubmissions
            }
        }

        /// Releases the turn into a provider call that fails once the returned gate opens.
        func submitToFailingTransport(_ turn: OracleTurn) async throws -> OracleTurnGate {
            let gate = OracleTurnGate()
            transportGates.append(gate)
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                await gate.hold()
                throw LateTransportFailure()
            }
            release(turn.queryID)
            try await wait(until: "The provider call is held") { gate.isHolding }
            return gate
        }

        func waitUntilHandled(_ turn: OracleTurn) async throws {
            try await waitForCompletionHandler(turn.queryID)
        }

        func waitForCompletionHandler(_ queryID: UUID) async throws {
            try await wait(until: "The turn's completion handler returned") { [self] in
                handledQueryIDs.contains(queryID)
            }
        }

        func outcome(of turn: OracleTurn) async throws -> Result<Value, Error> {
            try await outcome(of: turn.call)
        }

        /// The call's result, or a timeout when nothing ended the call.
        func outcome(of call: Task<Value, Error>) async throws -> Result<Value, Error> {
            let ended = XCTestExpectation(description: "The call ended")
            let join = Task { @MainActor in
                let result = await call.result
                ended.fulfill()
                return result
            }
            guard await XCTWaiter.fulfillment(of: [ended], timeout: Self.timeout) == .completed else {
                throw OracleTurnTimeout(description: ended.expectationDescription)
            }
            return await join.value
        }

        func wait(until description: String, _ condition: @MainActor () async -> Bool) async throws {
            guard await MCPWindowTestSupport.waitUntil(timeout: .seconds(Self.timeout), condition) else {
                throw OracleTurnTimeout(description: description)
            }
        }

        func shutDown() async {
            oracle.setOracleTurnObserverForTesting(nil)
            for gate in Array(gates.values) + transportGates {
                gate.open()
            }
            for stream in streams {
                await stream.finish()
            }
            for call in groupCalls {
                call.cancel()
                _ = await call.result
            }
            for call in calls {
                call.cancel()
                _ = await call.result
            }
        }
    }

    @MainActor
    struct MCPOracleCompletionPolicyFixture {
        let window: WindowState
        let root: URL
        let storageRoot: URL
        let workspaceID: UUID
        let tabID: UUID
        let connectionID: UUID
        let runID: UUID
        let sessionID: UUID
        let model: AIModel
        let stream: OracleControlledStream
        let previousShowModelPresets: Bool

        func answerWith(_ text: String) {
            window.oracleViewModel.setOracleTurnObserverForTesting(nil)
            window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { [stream] _, _ in
                let opened = await stream.makeStream()
                await stream.yield(ChatStreamOutput(text: text, reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                await stream.finish()
                return opened
            }
        }

        func savedAnswer(_ text: String = "Earlier") async throws -> ChatSession {
            let answer = StoredMessage(isUser: false, rawText: text, sequenceIndex: 0)
            var chat = ChatSession(workspaceID: workspaceID, composeTabID: tabID, messages: [answer])
            chat.fileURL = try await window.oracleViewModel.autosaveSession(chat)
            return chat
        }

        /// The chat list can still read the header of the damaged file.
        func damageMessages(in file: URL) throws -> Data {
            let text = try String(contentsOf: file, encoding: .utf8)
            let damaged = Data(text.replacingOccurrences(of: "\"rawText\"", with: "\"text\"").utf8)
            try damaged.write(to: file)
            return damaged
        }

        func copyToEarlierFolder(_ file: URL) throws -> URL {
            let earlier = WorkspaceDirectoryName.directoryName(name: "Earlier", id: workspaceID)
            let folder = storageRoot.appendingPathComponent(earlier).appendingPathComponent("Chats")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let sibling = folder.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.copyItem(at: file, to: sibling)
            return sibling
        }

        func configureRoster(_ extra: [String], primary: String? = nil, enabled: Bool = true) {
            var profile = GlobalSettingsStore.shared.globalAgentModelsProfile()
            profile.syncChatModelWithOracle = false
            profile.planningModelRaw = primary ?? model.rawValue
            profile.additionalOracleModelRaws = extra
            profile.additionalOraclesEnabled = enabled
            window.oracleViewModel.oracleProfileForTesting = profile
        }

        static func make(name: String) async throws -> Self {
            let storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("MCPOracleCompletionPolicyTests-storage-\(name)-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            await ChatDataService.test_setWorkspaceRootOverride(storageRoot)
            let previousShowModelPresets = GlobalSettingsStore.shared.mcpShowModelPresets()
            GlobalSettingsStore.shared.setMCPShowModelPresets(false, commit: false)
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            WindowStatesManager.shared.registerWindowState(window)
            await window.workspaceManager.awaitInitialized()

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("MCPOracleCompletionPolicyTests-\(name)-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let workspace = window.workspaceManager.createWorkspace(
                name: name,
                repoPaths: [root.path],
                ephemeral: true
            )
            await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: name)
            await window.oracleViewModel.loadSessionsFromWorkspace()
            let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.id)
            let createdTab = await window.promptManager.createBackgroundComposeTab(
                strategy: .blank,
                name: "Oracle policy"
            )
            let tab = try XCTUnwrap(createdTab)
            await window.promptManager.switchComposeTab(tab.id)
            let model = AIModel.openaiCustom(name: "oracle-policy-test")
            window.apiSettingsViewModel.isOpenAIKeyValid = true
            window.promptManager.planningModelName = model.rawValue
            await window.oracleViewModel.startNewChatSession()
            let sessionID = try XCTUnwrap(window.oracleViewModel.currentSessionID)
            let stream = OracleControlledStream()
            window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                await stream.makeStream()
            }
            let connectionID = UUID()
            let runID = UUID()
            let selection = StoredSelection()
            let snapshot = MCPServerViewModel.TabContextSnapshot(
                tabID: tab.id,
                windowID: window.windowID,
                workspaceID: workspaceID,
                promptText: tab.promptText,
                selection: selection,
                selectionRevision: window.workspaceManager.selectionRevisionForMCP(
                    workspaceID: workspaceID,
                    tabID: tab.id
                ),
                selectedMetaPromptIDs: tab.selectedMetaPromptIDs,
                selectedContextBuilderPromptIDs: tab.contextBuilder.selectedContextBuilderPromptIDs,
                tabName: tab.name,
                runID: runID,
                explicitlyBound: false
            )
            window.mcpServer.tabContextByConnectionID[connectionID] = snapshot
            window.mcpServer.setRequestMetadataOverrideForTesting(.init(
                connectionID: connectionID,
                clientName: "oracle-policy-test",
                windowID: window.windowID,
                runPurpose: .unknown
            ))

            return Self(
                window: window,
                root: root,
                storageRoot: storageRoot,
                workspaceID: workspaceID,
                tabID: tab.id,
                connectionID: connectionID,
                runID: runID,
                sessionID: sessionID,
                model: model,
                stream: stream,
                previousShowModelPresets: previousShowModelPresets
            )
        }

        func cleanup() async {
            window.mcpServer.setRequestMetadataOverrideForTesting(nil)
            window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting(nil)
            window.beginClose()
            WindowStatesManager.shared.unregisterWindowState(window)
            GlobalSettingsStore.shared.setMCPShowModelPresets(previousShowModelPresets, commit: false)
            await window.oracleViewModel.drainTrackedAutosaves(for: workspaceID)
            await window.workspaceFilesViewModel.stopFileWatchers()
            await ChatDataService.test_setWorkspaceRootOverride(nil)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: storageRoot)
        }
    }
#endif
