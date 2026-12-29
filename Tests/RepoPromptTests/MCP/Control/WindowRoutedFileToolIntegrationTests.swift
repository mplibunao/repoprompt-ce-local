import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    /// Calls that name a tab or window, over a real connection: file tools with only a hidden `_windowID` on a
    /// connection that never ran `bind_context`, and an agent's tools that name another tab or window.
    @MainActor
    final class WindowRoutedFileToolIntegrationTests: XCTestCase {
        /// An agent's tools work in its own tab. They refuse a call that names another tab or window, and a
        /// refused call leaves the agent's connection where it was.
        func testAnAgentsToolsRefuseAnotherTab() async throws {
            let additionalTools: Set = [MCPWindowToolName.setStatus, MCPWindowToolName.agentManage]
            try await withAgentBesideAnotherWindow(additionalTools: additionalTools) { fixture, agent, _ in
                let own = fixture.contextA
                let other = fixture.contextB
                let server = own.window.mcpServer
                let manager = fixture.networkManager
                let created = await own.window.promptManager.createBackgroundComposeTab(strategy: .blank, name: "Sibling")
                let siblingTabID = try XCTUnwrap(created).id

                @MainActor
                func reply(_ tool: String, _ arguments: [String: Any], naming named: [String: Any]) async throws -> String {
                    try await MCPWindowTestSupport.toolResultText(
                        agent.callTool(name: tool, arguments: arguments.merging(named) { $1 })
                    )
                }

                let file = other.fileURL.path
                let newFile = other.rootURL.appendingPathComponent("New.swift")
                let calls: [(tool: String, arguments: [String: Any])] = [
                    (MCPWindowToolName.manageSelection, ["op": "add", "paths": [file]]),
                    (MCPWindowToolName.workspaceContext, [:]),
                    (MCPWindowToolName.prompt, ["op": "set", "text": "Changed"]),
                    (MCPWindowToolName.prompt, ["op": "clear"]),
                    (MCPWindowToolName.getFileTree, ["type": "files"]),
                    (MCPWindowToolName.getCodeStructure, ["paths": [file]]),
                    (MCPWindowToolName.readFile, ["path": file]),
                    (MCPWindowToolName.search, ["pattern": "distinctMCPConnectionSentinelB"]),
                    (MCPWindowToolName.applyEdits, ["path": file, "search": "sentinel-b", "replace": "changed"]),
                    (MCPWindowToolName.fileActions, ["action": "create", "path": newFile.path, "content": ""]),
                    (MCPWindowToolName.git, ["op": "status"]),
                    (MCPWindowToolName.manageWorktree, ["op": "list"]),
                    (MCPWindowToolName.manageWorktree, ["op": "create", "session_id": UUID().uuidString]),
                    (MCPWindowToolName.manageWorktree, ["op": "apply", "session_id": UUID().uuidString]),
                    (MCPWindowToolName.manageWorktree, ["op": "unbind"]),
                    (MCPWindowToolName.agentManage, [
                        "op": "extract_handoff", "session_id": UUID().uuidString, "include_file_contents": true
                    ]),
                    (MCPWindowToolName.oracleChatLog, [:]),
                    (MCPWindowToolName.askOracle, ["message": "Question"]),
                    (MCPWindowToolName.contextBuilder, ["instructions": "Question", "response_type": "clarify"]),
                    (MCPWindowToolName.setStatus, ["session_name": "Changed"]),
                    (MCPWindowToolName.askUser, ["question": "Question"]),
                    (MCPWindowToolName.shareThoughts, ["thoughts": "Thought"]),
                    (MCPWindowToolName.waitForNextInstruction, ["prompt": "Prompt"])
                ]
                let otherWindow: [String: Any] = ["_windowID": other.window.windowID]
                let elsewhere: [(label: String, named: [String: Any])] = [
                    ("another window", otherWindow),
                    ("a tab in another window", ["context_id": other.tabID.uuidString]),
                    ("another tab in its window", ["context_id": siblingTabID.uuidString]),
                    ("another tab in its window, by `_tabID`", ["_tabID": " \(siblingTabID.uuidString)"]),
                    ("its own tab in another window", ["context_id": own.tabID.uuidString, "_windowID": other.window.windowID]),
                    ("an unknown tab", ["context_id": UUID().uuidString]),
                    ("a text that isn't a tab ID", ["_tabID": "tab"]),
                    ("its own tab and another one", ["context_id": own.tabID.uuidString, "_tabID": siblingTabID.uuidString]),
                    ("an unknown window", ["_windowID": Int(Int32.max)])
                ]
                let refusal = "A call that names another tab is refused"
                let tabIDs = [own.tabID, siblingTabID]
                _ = try await reply(MCPWindowToolName.prompt, ["op": "set", "text": "Prompt with text"], naming: [:])
                let ownPrompt = try await reply(MCPWindowToolName.prompt, ["op": "get"], naming: [:])
                XCTAssertTrue(ownPrompt.contains("Prompt with text"), ownPrompt)
                let prompts = tabIDs.map { own.window.workspaceManager.composeTab(with: $0)?.promptText }
                let clear: [String: Any] = ["op": "clear"]
                for (label, named) in elsewhere {
                    for (tool, arguments) in calls {
                        let text = try await reply(tool, arguments, naming: named)
                        XCTAssertTrue(text.contains(refusal), "\(tool), \(label): \(text)")
                    }
                    // Wherever the call names it, and whatever else it holds.
                    let call = clear.merging(named) { $1 }
                    let json = try String(decoding: JSONSerialization.data(withJSONObject: call), as: UTF8.self)
                    let null = clear.merging(named.mapValues { _ in NSNull() }) { $1 }
                    let blank = clear.merging(named.mapValues { _ in " " }) { $1 }
                    let forms: [[String: Any]] = [
                        ["input": json],
                        ["args": clear].merging(named) { $1 },
                        ["args": null].merging(named) { $1 },
                        call.merging(["args": [Any]()]) { $1 },
                        ["args": clear.merging(["args": call]) { $1 }],
                        ["args": clear.merging(["args": null]) { $1 }].merging(named) { $1 },
                        ["args": clear.merging(["args": blank]) { $1 }].merging(named) { $1 },
                        ["args": [MCPWindowToolName.prompt: clear.merging(["args": call]) { $1 }]],
                        ["args": [MCPWindowToolName.prompt: clear.merging(["args": json]) { $1 }]]
                    ]
                    for form in forms {
                        let text = try await reply(MCPWindowToolName.prompt, form, naming: [:])
                        XCTAssertTrue(text.contains(refusal), "\(label), \(form): \(text)")
                    }
                }
                let promptAfter = try await reply(
                    MCPWindowToolName.prompt, ["args": ["op": "get", "args": clear] as [String: Any]], naming: [:]
                )
                XCTAssertTrue(promptAfter.contains("Prompt with text"), promptAfter)
                XCTAssertEqual(tabIDs.map { own.window.workspaceManager.composeTab(with: $0)?.promptText }, prompts)
                await manager.setRunPurpose(.discoverRun, for: agent.connectionID)
                let contextBuilder = try await reply(MCPWindowToolName.readFile, ["path": file], naming: otherWindow)
                XCTAssertTrue(contextBuilder.contains(refusal), contextBuilder)
                await manager.setRunPurpose(.agentModeRun, for: agent.connectionID)

                XCTAssertTrue(try String(contentsOf: other.fileURL, encoding: .utf8).contains(other.sentinel))
                XCTAssertFalse(FileManager.default.fileExists(atPath: newFile.path))
                XCTAssertNil(other.window.mcpServer.tabContextByConnectionID[agent.connectionID])
                XCTAssertEqual(own.window.workspaceManager.composeTab(with: siblingTabID)?.name, "Sibling")

                // `history` may name any window. The agent's connection stays in its own.
                let ownNames: [[String: Any]] = [[:], ["context_id": own.tabID.uuidString], ["_windowID": own.window.windowID]]
                for named in ownNames {
                    let history = try await agent.callTool(
                        name: MCPWindowToolName.history, arguments: ["op": "list_sessions"].merging(otherWindow) { $1 }
                    )
                    XCTAssertFalse(history.rawJSON.contains("\"isError\":true"), history.rawJSON)
                    let window = await manager.selectedWindow(for: agent.connectionID)
                    XCTAssertEqual(window, own.window.windowID)
                    let text = try await reply(MCPWindowToolName.readFile, ["path": own.fileURL.path], naming: named)
                    XCTAssertTrue(text.contains(own.sentinel), "\(named): \(text)")
                }

                // With a `session_id`, `unbind` works in the window that has the session.
                let unbound = try await reply(
                    MCPWindowToolName.manageWorktree, ["op": "unbind", "all": true, "session_id": UUID().uuidString], naming: otherWindow
                )
                XCTAssertFalse(unbound.contains(refusal), unbound)

                // `agent_manage` binds its caller to the session that it creates or resumes, but never an agent.
                try server.bindCurrentRequestToTabIfPossible(tabID: siblingTabID, metadata: .init(
                    connectionID: agent.connectionID, clientName: nil, windowID: own.window.windowID, runPurpose: .agentModeRun,
                    tabContextHint: .init(tabID: siblingTabID, workspaceID: own.workspaceID, windowID: own.window.windowID)
                ))
                XCTAssertEqual(server.tabContextByConnectionID[agent.connectionID]?.tabID, own.tabID)
            }
        }

        /// A tab or window that a call names is the route of the call, also beside or in `args`. The tool doesn't get it
        /// as an argument.
        func testANamedTabIsTheRouteOfACallAndNoArgument() throws {
            let tabID = UUID()
            let start = ["op": Value.string("start")]
            for text in [tabID.uuidString, " \(tabID.uuidString)\n"] {
                let named = ["_tabID": Value.string(text), "_windowID": .int(7)]
                let call = start.merging(named) { $1 }
                let json = try Value.string(String(decoding: JSONEncoder().encode(call), as: UTF8.self))
                let tool = MCPWindowToolName.agentRun
                let calls: [[String: Value]] = [
                    call,
                    ["args": .object(call)],
                    ["args": .object(start)].merging(named) { $1 },
                    call.merging(["args": .array([])]) { $1 },
                    ["args": .object([tool: .object(start.merging(["args": .object(call)]) { $1 })])],
                    ["args": .object([tool: .object(start.merging(["args": json]) { $1 })])],
                    [tool: .object(start.merging(["args": json]) { $1 })]
                ]
                for arguments in calls {
                    let normalized = MCPToolArgsNormalizer.normalize(
                        params: arguments, originalToolName: tool, canonicalToolName: tool
                    )
                    XCTAssertEqual(normalized.tabID, tabID, "\(arguments)")
                    XCTAssertEqual(normalized.windowID, 7, "\(arguments)")
                    XCTAssertEqual(normalized.payload.filter { $0.key != "args" }, start, "\(arguments)")
                }
            }
            let nested = MCPToolArgsNormalizer.normalize(
                params: ["args": .object(["op": .string("get"), "args": .object(["op": .string("clear")])])],
                originalToolName: MCPWindowToolName.prompt, canonicalToolName: MCPWindowToolName.prompt
            )
            XCTAssertEqual(nested.payload["op"], .string("get"))
        }

        /// After a refused question that names another window's tab, the agent's next question makes a chat in its own
        /// tab and workspace, and none in the other window.
        func testAnAgentAsksInItsOwnWorkspaceAfterARefusedQuestion() async throws {
            let storage = FileManager.default.temporaryDirectory.appendingPathComponent("agent-question-\(UUID().uuidString)")
            await ChatDataService.test_setWorkspaceRootOverride(storage)
            let previousShowModelPresets = GlobalSettingsStore.shared.mcpShowModelPresets()
            GlobalSettingsStore.shared.setMCPShowModelPresets(false, commit: false)
            addTeardownBlock { @MainActor in
                GlobalSettingsStore.shared.setMCPShowModelPresets(previousShowModelPresets, commit: false)
                await ChatDataService.test_setWorkspaceRootOverride(nil)
                try? FileManager.default.removeItem(at: storage)
            }
            try await withAgentBesideAnotherWindow(additionalTools: [MCPWindowToolName.askOracle]) { fixture, agent, runID in
                let own = fixture.contextA
                let other = fixture.contextB
                for window in [own.window, other.window] {
                    await window.oracleViewModel.loadSessionsFromWorkspace()
                    window.apiSettingsViewModel.isOpenAIKeyValid = true
                    window.promptManager.planningModelName = AIModel.openaiCustom(name: "own-workspace-test").rawValue
                    window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                        let stream = OracleControlledStream()
                        let opened = await stream.makeStream()
                        await stream.yield(ChatStreamOutput(text: "Answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                        await stream.finish()
                        return opened
                    }
                }
                let agents = own.window.agentModeViewModel
                let session = await agents.ensureSessionReady(tabID: own.tabID)
                _ = agents.test_installPersistentSessionBinding(sessionID: UUID(), on: session)
                session.installRunID(runID)
                session.runState = .running
                let otherChats = other.window.oracleViewModel.sessions.map(\.id)

                let refused = try await MCPWindowTestSupport.toolResultText(agent.callTool(
                    name: MCPWindowToolName.askOracle,
                    arguments: ["message": "Question", "new_chat": true, "context_id": other.tabID.uuidString]
                ))
                XCTAssertTrue(refused.contains("A call that names another tab is refused"), refused)
                let answer = try await MCPWindowTestSupport.toolResultText(agent.callTool(
                    name: MCPWindowToolName.askOracle,
                    arguments: ["message": "Question", "new_chat": true]
                ))
                XCTAssertTrue(answer.contains("Answer"), answer)

                let chats = own.window.oracleViewModel.sessions.filter { $0.agentModeRunID == runID }
                XCTAssertEqual(chats.map(\.composeTabID), [own.tabID])
                XCTAssertEqual(chats.map(\.workspaceID), [own.workspaceID])
                XCTAssertEqual(other.window.oracleViewModel.sessions.map(\.id), otherChats)
                for context in [own, other] {
                    await context.window.oracleViewModel.drainTrackedAutosaves(for: context.workspaceID)
                    context.window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting(nil)
                }
            }
        }

        /// An agent asks in the window of its run, also right after a call in another window.
        func testAnAgentAsksOnlyInTheWindowOfItsRun() async throws {
            try await withAgentBesideAnotherWindow(additionalTools: [MCPWindowToolName.askOracle]) { fixture, agent, _ in
                let own = fixture.contextA
                let other = fixture.contextB
                var askedIn: [Int] = []
                for window in [own.window, other.window] {
                    window.mcpServer.setOracleChatSendOverrideForTesting { _, _, _, _ in
                        askedIn.append(window.windowID)
                        return ["chat_id": .string("own-window"), "response": .string("Answer")]
                    }
                }
                defer {
                    for window in [own.window, other.window] {
                        window.mcpServer.setOracleChatSendOverrideForTesting(nil)
                    }
                }
                @MainActor
                func ask(_ named: [String: Any] = [:]) async throws -> String {
                    try await MCPWindowTestSupport.toolResultText(agent.callTool(
                        name: MCPWindowToolName.askOracle, arguments: ["message": "Question"].merging(named) { $1 }
                    ))
                }
                let otherWindow: [String: Any] = ["_windowID": other.window.windowID]

                let named = try await ask(otherWindow)
                XCTAssertTrue(named.contains("A call that names another tab is refused"), named)
                XCTAssertEqual(askedIn, [])
                for ownNames in [[:], ["_windowID": own.window.windowID]] {
                    let answer = try await ask(ownNames)
                    XCTAssertTrue(answer.contains("Answer"), answer)
                }
                XCTAssertEqual(askedIn, [own.window.windowID, own.window.windowID])

                let history = try await agent.callTool(
                    name: MCPWindowToolName.history, arguments: ["op": "list_sessions"].merging(otherWindow) { $1 }
                )
                XCTAssertFalse(history.rawJSON.contains("\"isError\":true"), history.rawJSON)
                let afterHistory = try await ask()
                XCTAssertTrue(afterHistory.contains("Answer"), afterHistory)
                XCTAssertEqual(askedIn, [Int](repeating: own.window.windowID, count: 3))
            }
        }

        /// `history` runs in the window whose tab or window the call names, and the agent's connection stays in its own.
        func testAnAgentsHistoryCallRunsInTheWindowThatItNames() async throws {
            try await withAgentBesideAnotherWindow { fixture, agent, _ in
                let other = fixture.contextB
                let manager = fixture.networkManager
                let windows = CallWindows()
                await manager.debugSetBeforeToolResultFormattingForTesting { _, _ in
                    await windows.append(ServerNetworkManager.shared.currentConnectionWindowID())
                }
                let named: [[String: Any]] = [["_windowID": other.window.windowID], ["context_id": other.tabID.uuidString]]
                for named in named {
                    let history = try await agent.callTool(
                        name: MCPWindowToolName.history, arguments: ["op": "list_sessions"].merging(named) { $1 }
                    )
                    XCTAssertFalse(history.rawJSON.contains("\"isError\":true"), history.rawJSON)
                }
                await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                let seen = await windows.values
                XCTAssertEqual(seen, [other.window.windowID, other.window.windowID])
                let stays = await manager.selectedWindow(for: agent.connectionID)
                XCTAssertEqual(stays, fixture.contextA.window.windowID)
            }
        }

        private actor CallWindows {
            private(set) var values: [Int?] = []

            func append(_ window: Int?) {
                values.append(window)
            }
        }

        /// Runs `body` with two windows that show different projects, and an agent whose run has the tab of `contextA`.
        /// As in the app, the other window has the agent's workspace stored too.
        private func withAgentBesideAnotherWindow(
            additionalTools: Set<String> = [],
            _ body: @MainActor (_ fixture: PersistentMCPTestFixture, _ agent: PersistentMCPTestEndpoint, _ runID: UUID) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let contexts = [fixture.contextA, fixture.contextB]
                var endpoint: PersistentMCPTestEndpoint?
                @MainActor
                func cleanup() async {
                    if let endpoint {
                        await MCPReadAutoSelectionRecoveryIntegrationTests.cleanupEndpoint(endpoint, manager: fixture.networkManager)
                    }
                    for context in contexts {
                        _ = await context.window.mcpServer.setWindowToolsEnabled(false)
                    }
                    await fixture.cleanup()
                }
                do {
                    let ownWorkspace = try XCTUnwrap(
                        fixture.contextA.window.workspaceManager.workspaces.first { $0.id == fixture.contextA.workspaceID }
                    )
                    fixture.contextB.window.workspaceManager.workspaces.append(ownWorkspace)
                    for context in contexts {
                        try await fixture.registerDomainWorkspace(context)
                        try await MCPWindowTestSupport.activateWorkspace(context, reason: "WindowRoutedFileToolIntegrationTests")
                        let toolsEnabled = await context.window.mcpServer.setWindowToolsEnabled(true)
                        XCTAssertTrue(toolsEnabled)
                    }
                    let runID = UUID()
                    let agent = try await MCPReadAutoSelectionRecoveryIntegrationTests.makeBoundEndpoint(
                        label: "own-tab", fixture: fixture, agentModeRunID: runID, additionalTools: additionalTools
                    )
                    endpoint = agent
                    // The first call of a run binds its tab in its own window.
                    _ = try await agent.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                    XCTAssertNotNil(fixture.contextA.window.mcpServer.tabContextByConnectionID[agent.connectionID]?.runID)
                    try await body(fixture, agent, runID)
                    await cleanup()
                } catch {
                    await cleanup()
                    throw error
                }
            }
        }

        func testWindowRoutedFileToolsSucceedWithoutConnectionBinding() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let server = context.window.mcpServer
                do {
                    XCTAssertNotNil(server.domainRoutingCoordinator)
                    XCTAssertNotNil(server.domainWorkspaceAuthorityClient)
                    try await fixture.registerDomainWorkspace(context)
                    try await MCPWindowTestSupport.activateWorkspace(context, reason: "WindowRoutedFileToolIntegrationTests")
                    let toolsEnabled = await server.setWindowToolsEnabled(true)
                    XCTAssertTrue(toolsEnabled)
                    let endpoint = try fixture.endpointA()
                    let tabIdentity = WorkspaceSelectionIdentity(workspaceID: context.workspaceID, tabID: context.tabID)
                    let selectionBefore = context.window.workspaceManager.composeTab(for: tabIdentity)?.selection

                    let calls: [(name: String, arguments: [String: Any], expected: String)] = [
                        (MCPWindowToolName.readFile, ["path": context.fileURL.path], context.sentinel),
                        (MCPWindowToolName.search, ["pattern": "distinctMCPConnectionSentinelA"], context.fileURL.lastPathComponent),
                        (MCPWindowToolName.getFileTree, ["type": "roots"], context.rootURL.lastPathComponent)
                    ]
                    for call in calls {
                        var arguments = call.arguments
                        arguments["_windowID"] = context.window.windowID
                        let response = try await endpoint.callTool(name: call.name, arguments: arguments)
                        let text = try MCPWindowTestSupport.toolResultText(response)
                        XCTAssertFalse(response.rawJSON.contains("\"isError\":true"), "\(call.name): \(response.rawJSON)")
                        XCTAssertFalse(text.contains("workspace_authority"), "\(call.name): \(text)")
                        XCTAssertFalse(text.contains("Workspace authority unavailable"), "\(call.name): \(text)")
                        XCTAssertTrue(text.contains(call.expected), "\(call.name): \(text)")
                    }

                    // The fixture root is not a git checkout, so committed code structure reports
                    // `git_root_unavailable`; reaching that projection means file authority resolved.
                    let structure = try await endpoint.callTool(
                        name: MCPWindowToolName.getCodeStructure,
                        arguments: [
                            "paths": [context.fileURL.path],
                            "_windowID": context.window.windowID,
                            "_rawJSON": true
                        ]
                    )
                    let structureData = try XCTUnwrap(MCPWindowTestSupport.toolResultText(structure).data(using: .utf8))
                    let structureReply = try JSONDecoder().decode(
                        ToolResultDTOs.CodeStructureReplyDTO.self,
                        from: structureData
                    )
                    XCTAssertFalse(
                        structureReply.issues.contains { $0.code.hasPrefix("workspace_authority") },
                        structure.rawJSON
                    )

                    XCTAssertNil(server.tabContextByConnectionID[endpoint.connectionID])
                    XCTAssertEqual(context.window.workspaceManager.composeTab(for: tabIdentity)?.selection, selectionBefore)
                    _ = await server.setWindowToolsEnabled(false)
                    await fixture.cleanup()
                } catch {
                    _ = await server.setWindowToolsEnabled(false)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// The window's active tab is bound to a worktree whose folder was deleted, through its Agent
        /// session or through the tab's own worktree scope. Reads refuse with the tab and worktree
        /// identity instead of a generic authority failure, and never fall back to the canonical
        /// checkout.
        func testFileReadsReportDeletedWorktreeWithoutCanonicalFallback() async throws {
            for owner in MissingWorktreeOwner.allCases {
                try await assertFileReadsReportDeletedWorktree(ownedBy: owner)
            }
        }

        private func assertFileReadsReportDeletedWorktree(ownedBy owner: MissingWorktreeOwner) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let server = context.window.mcpServer
                let store = context.window.workspaceFileContextStore
                let sessionID = UUID()
                let projectionOwnerID = owner == .tab ? context.tabID : sessionID
                let boundConnectionID = UUID()
                let previousProvider = server.agentWorktreeBindingStateProvider
                let previousResolver = server.agentWorktreeBindingStateResolver
                @MainActor
                func cleanup() async {
                    server.removeTabContext(
                        forConnectionID: boundConnectionID,
                        clientName: nil,
                        windowID: nil,
                        runID: nil
                    )
                    server.agentWorktreeBindingStateProvider = previousProvider
                    server.agentWorktreeBindingStateResolver = previousResolver
                    await WorkspaceRootBindingProjectionMaterializer(store: store).release(sessionID: projectionOwnerID)
                    _ = await server.setWindowToolsEnabled(false)
                    await fixture.cleanup()
                }
                do {
                    try await fixture.registerDomainWorkspace(context)
                    try await MCPWindowTestSupport.activateWorkspace(context, reason: "WindowRoutedFileToolIntegrationTests")
                    let toolsEnabled = await server.setWindowToolsEnabled(true)
                    XCTAssertTrue(toolsEnabled)
                    let endpoint = try fixture.endpointA()

                    let worktreeRoot = fixture.rootURL.appendingPathComponent("stale-worktree", isDirectory: true)
                    let worktreeFile = worktreeRoot
                        .appendingPathComponent("Sources", isDirectory: true)
                        .appendingPathComponent(context.fileURL.lastPathComponent)
                    try FileManager.default.createDirectory(
                        at: worktreeFile.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    let worktreeSentinel = "let staleWorktreeSentinel = \"worktree-only\""
                    try "\(worktreeSentinel)\n".write(to: worktreeFile, atomically: true, encoding: .utf8)
                    let binding = AgentSessionWorktreeBinding(
                        id: "stale-worktree-binding",
                        repositoryID: "stale-worktree-repo",
                        repoKey: context.rootURL.path,
                        logicalRootPath: context.rootURL.path,
                        logicalRootName: context.rootURL.lastPathComponent,
                        worktreeID: "stale-worktree-id",
                        worktreeRootPath: worktreeRoot.path,
                        worktreeName: "stale-worktree",
                        branch: "bugfix/stale-worktree",
                        source: "test"
                    )
                    let workspaceManager = context.window.workspaceManager
                    let workspaceIndex = try XCTUnwrap(workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
                    let tabIndex = try XCTUnwrap(
                        workspaceManager.workspaces[workspaceIndex].composeTabs.firstIndex { $0.id == context.tabID }
                    )
                    switch owner {
                    case .agentSession:
                        server.agentWorktreeBindingStateProvider = { _, _ in .hydrated([binding]) }
                        server.agentWorktreeBindingStateResolver = { _, _ in .hydrated([binding]) }
                        workspaceManager.workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = sessionID
                    case .tab:
                        workspaceManager.workspaces[workspaceIndex].composeTabs[tabIndex].worktreeScope = .bound([binding])
                    }
                    let tabName = workspaceManager.workspaces[workspaceIndex].composeTabs[tabIndex].name
                    let tabIdentity = WorkspaceSelectionIdentity(workspaceID: context.workspaceID, tabID: context.tabID)
                    let selectionBefore = workspaceManager.composeTab(for: tabIdentity)?.selection

                    // While the folder exists, an unbound read is served from the worktree.
                    let healthyRead = try await MCPWindowTestSupport.toolResultText(endpoint.callTool(
                        name: MCPWindowToolName.readFile,
                        arguments: ["path": context.fileURL.path, "_windowID": context.window.windowID]
                    ))
                    XCTAssertTrue(healthyRead.contains(worktreeSentinel), "\(owner): \(healthyRead)")
                    XCTAssertFalse(healthyRead.contains(context.sentinel), "\(owner): \(healthyRead)")

                    // A connection bound while the folder exists holds frozen authority for the tab.
                    let authority = try await server.resolveFileToolAuthority(
                        tabID: context.tabID,
                        workspaceID: context.workspaceID
                    )
                    XCTAssertNotNil(authority.lookupContext.bindingProjection)
                    try server.bindTabForConnection(
                        connectionID: boundConnectionID,
                        clientName: "WindowRoutedFileToolIntegrationTests",
                        tabID: context.tabID,
                        workspaceID: context.workspaceID,
                        windowID: context.window.windowID,
                        frozenFileToolAuthority: authority
                    )

                    try FileManager.default.removeItem(at: worktreeRoot)

                    let expected = MCPUnavailableWorktreeDiagnostic(
                        binding: binding,
                        routeContext: .init(tabName: tabName, windowID: context.window.windowID)
                    )
                    XCTAssertFalse(expected.message.contains(fixture.rootURL.path), expected.message)

                    // Unbound leg: calls without a tab argument route to the stale active tab.
                    @MainActor
                    func rawCall<Reply: Decodable>(
                        _ tool: String,
                        _ arguments: [String: Any],
                        as _: Reply.Type
                    ) async throws -> Reply {
                        var arguments = arguments
                        arguments["_windowID"] = context.window.windowID
                        arguments["_rawJSON"] = true
                        let response = try await endpoint.callTool(name: tool, arguments: arguments)
                        let text = try MCPWindowTestSupport.toolResultText(response)
                        XCTAssertFalse(text.contains(context.sentinel), "\(tool): \(text)")
                        XCTAssertFalse(text.contains(worktreeSentinel), "\(tool): \(text)")
                        let data = try XCTUnwrap(text.data(using: .utf8))
                        return try JSONDecoder().decode(Reply.self, from: data)
                    }

                    let read = try await rawCall(
                        MCPWindowToolName.readFile,
                        ["path": context.fileURL.path],
                        as: ToolResultDTOs.ReadFileReply.self
                    )
                    XCTAssertEqual(read.content, "")
                    XCTAssertEqual(read.displayPath, context.fileURL.path)
                    XCTAssertEqual(read.errorCode, "worktree_scope_unavailable", "\(owner)")
                    XCTAssertEqual(read.errorMessage, expected.message, "\(owner)")
                    XCTAssertEqual(read.retryable, false)
                    XCTAssertNil(read.retryAfterMilliseconds)

                    let search = try await rawCall(
                        MCPWindowToolName.search,
                        ["pattern": "Sentinel"],
                        as: ToolResultDTOs.SearchResultDTO.self
                    )
                    XCTAssertEqual(search.totalMatches, 0)
                    XCTAssertEqual(search.errorCode, "worktree_scope_unavailable")
                    XCTAssertEqual(search.errorMessage, expected.summary)
                    XCTAssertEqual(search.suggestion, expected.recovery)
                    XCTAssertEqual(search.retryable, false)
                    XCTAssertNil(search.retryAfterMilliseconds)

                    for treeType in ["roots", "files"] {
                        let tree = try await rawCall(
                            MCPWindowToolName.getFileTree,
                            ["type": treeType],
                            as: ToolResultDTOs.FileTreeDTO.self
                        )
                        XCTAssertEqual(tree.rootsCount, 0, treeType)
                        XCTAssertEqual(tree.tree, expected.message, treeType)
                        XCTAssertEqual(tree.note, "Bound worktree folder unavailable", treeType)
                        XCTAssertEqual(tree.errorCode, "worktree_scope_unavailable", treeType)
                        XCTAssertEqual(tree.retryable, false, treeType)
                        XCTAssertNil(tree.retryAfterMilliseconds, treeType)
                    }

                    let structure = try await rawCall(
                        MCPWindowToolName.getCodeStructure,
                        ["paths": [context.fileURL.path]],
                        as: ToolResultDTOs.CodeStructureReplyDTO.self
                    )
                    XCTAssertEqual(structure.status, .unavailable)
                    XCTAssertEqual(structure.files, [])
                    XCTAssertTrue(structure.roots.isEmpty)
                    XCTAssertEqual(structure.issues.map(\.code), ["worktree_scope_unavailable"])
                    XCTAssertEqual(structure.issues.map(\.message), [expected.message])
                    XCTAssertEqual(structure.issues.map(\.retryable), [false])
                    XCTAssertEqual(structure.issues.map(\.retryAfterMilliseconds), [nil])
                    XCTAssertEqual(structure.retry?.retryable, false)
                    XCTAssertNil(structure.retry?.retryAfterMilliseconds)

                    // The formatted read shows the refusal and its message.
                    let formattedRead = try await MCPWindowTestSupport.toolResultText(endpoint.callTool(
                        name: MCPWindowToolName.readFile,
                        arguments: ["path": context.fileURL.path, "_windowID": context.window.windowID]
                    ))
                    XCTAssertTrue(formattedRead.hasPrefix("## File Read ❌"), formattedRead)
                    XCTAssertTrue(formattedRead.contains(expected.message), formattedRead)
                    XCTAssertFalse(formattedRead.contains("Retryable"), formattedRead)

                    // The formatted code structure prints the message whole, with no generic retry line.
                    let formattedStructure = try await MCPWindowTestSupport.toolResultText(endpoint.callTool(
                        name: MCPWindowToolName.getCodeStructure,
                        arguments: ["paths": [context.fileURL.path], "_windowID": context.window.windowID]
                    ))
                    XCTAssertEqual(formattedStructure, "## Code Structure ❌ unavailable — \(expected.message)")

                    XCTAssertNil(server.tabContextByConnectionID[endpoint.connectionID])
                    XCTAssertEqual(workspaceManager.composeTab(for: tabIdentity)?.selection, selectionBefore)

                    // Bound leg: the frozen authority captured before deletion reports the same refusal.
                    do {
                        _ = try await server.requiredFileToolLookupContext(from: MCPServerViewModel.RequestMetadata(
                            connectionID: boundConnectionID,
                            clientName: "WindowRoutedFileToolIntegrationTests",
                            windowID: context.window.windowID
                        ))
                        XCTFail("Frozen authority for a deleted worktree must not resolve")
                    } catch let failure as MCPServerViewModel.FileToolAuthorityFailure {
                        XCTAssertEqual(failure, .unavailableWorktree(expected), "\(owner)")
                    }
                    await cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await cleanup()
                    throw error
                }
            }
        }
    }
#endif
