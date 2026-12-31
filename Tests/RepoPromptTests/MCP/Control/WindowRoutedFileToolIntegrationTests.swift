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

        /// An agent changes the worktree of its own session, of sessions that it started, and of those below them. The
        /// dispatcher refuses any other change, and leaves the window that the call names as it was. For a child in
        /// another project, the run also needs a grant for that project's folder.
        func testAnAgentChangesTheWorktreeOnlyOfItsOwnAndStartedSessions() async throws {
            try await withAgentBesideAnotherWindow(startsSessions: true) { fixture, agent, _ in
                let own = fixture.contextA
                let other = fixture.contextB
                let git = try ReviewGitRepositoryFixture(name: "linked-worktrees", parentDirectory: fixture.rootURL)
                for (name, context) in [("own", own), ("other", other)] {
                    try git.initializeRepository(at: context.rootURL)
                    try git.runGit(["add", "-A"], at: context.rootURL)
                    try git.commit("Initial commit", at: context.rootURL)
                    try git.runGit(["worktree", "add", "-b", "linked", git.sandbox.appendingPathComponent(name).path], at: context.rootURL)
                }
                let ownID = await addAgentsSession(in: own)
                let sibling = await own.window.promptManager.createBackgroundComposeTab(strategy: .blank, name: "Sibling")
                let siblingTabID = try XCTUnwrap(sibling).id

                let unrelatedID = try await addSession(in: own).sessionID
                let unrelatedElsewhereID = try await addSession(in: other).sessionID

                @MainActor
                func call(_ tool: String, _ arguments: [String: Any], naming named: [String: Any] = [:]) async throws -> PersistentMCPTestRPCResponse {
                    try await agent.callTool(name: tool, arguments: arguments.merging(named) { $1 }.merging(["_rawJSON": true]) { $1 })
                }
                @MainActor
                func change(_ operation: [String: Any], of sessionID: UUID, naming named: [String: Any] = [:]) async throws -> String {
                    try await call(
                        MCPWindowToolName.manageWorktree,
                        operation.merging(["session_id": sessionID.uuidString]) { $1 },
                        naming: named
                    ).rawJSON
                }

                let elsewhere: [String: Any] = ["_windowID": other.window.windowID]
                let unbind: [String: Any] = ["op": "unbind", "all": true]
                let changes: [[String: Any]] = [
                    unbind, ["op": "bind", "worktree": "@branch:linked"], ["op": "select", "worktree": "@branch:linked"]
                ]
                let notItsSession = "only of its own session, sessions that it started, and those below them"
                for operation in changes {
                    let ownWindow = try await change(operation, of: unrelatedID)
                    XCTAssertTrue(ownWindow.contains(notItsSession), ownWindow)
                    for named in [elsewhere, ["context_id": other.tabID.uuidString]] {
                        let unrelated = try await change(operation, of: unrelatedElsewhereID, naming: named)
                        XCTAssertTrue(unrelated.contains(notItsSession), unrelated)
                        let itself = try await change(operation, of: ownID, naming: named)
                        XCTAssertTrue(itself.contains("A call that names another tab is refused"), itself)
                    }
                }
                let created = try await change(["op": "create", "branch": "feature/other", "bind": true], of: unrelatedID)
                XCTAssertTrue(created.contains(notItsSession), created)
                let merge = try await change(["op": "status"], of: unrelatedID)
                XCTAssertTrue(merge.contains("must match the routed Agent Mode session"), merge)
                XCTAssertNil(other.window.mcpServer.tabContextByConnectionID[agent.connectionID])
                XCTAssertNil(other.window.workspaceManager.composeTab(with: own.tabID)?.activeAgentSessionID)
                XCTAssertFalse(other.window.agentModeViewModel.isSession(ownID, inTreeOf: ownID))
                let ownChange = try await change(unbind, of: ownID)
                XCTAssertFalse(ownChange.contains("\"isError\":true"), ownChange)

                let model = AgentModelSelectionID(agentRaw: AgentProviderKind.cursor.rawValue, modelRaw: "grok-4.6").rawValue
                let destinations: [(named: [String: Any], context: PersistentMCPTestContext)] = [
                    ([:], own), (["context_id": siblingTabID.uuidString], own),
                    (elsewhere, other), (["context_id": other.tabID.uuidString], other)
                ]
                for (named, context) in destinations {
                    let window: [String: Any] = ["_windowID": context.window.windowID]
                    let reply = try await call(
                        MCPWindowToolName.agentManage, ["op": "create_session", "model_id": model], naming: named
                    )
                    let text = try MCPWindowTestSupport.toolResultText(reply)
                    let child = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], text)
                    XCTAssertEqual(child["parent_session_id"] as? String, ownID.uuidString, text)
                    let childID = try XCTUnwrap((child["session_id"] as? String).flatMap(UUID.init(uuidString:)), text)

                    let list = try await call(MCPWindowToolName.agentManage, ["op": "list_sessions"], naming: named).rawJSON
                    XCTAssertTrue(list.contains(childID.uuidString), list)
                    for unrelated in [unrelatedID, unrelatedElsewhereID] {
                        XCTAssertFalse(list.contains(unrelated.uuidString), list)
                    }

                    let children = context.window.agentModeViewModel
                    let bound = try await change(["op": "bind", "worktree": "@branch:linked"], of: childID, naming: window)
                    let branches = children.worktreeBindings(forAgentSessionID: childID).map(\.branch)
                    if context === own {
                        XCTAssertEqual(branches, ["linked"], bound)
                    } else {
                        XCTAssertTrue(bound.contains("no active grant covers this operation"), bound)
                        XCTAssertEqual(branches, [])
                    }
                    let childTabID = children.sessions.values.first { $0.activeAgentSessionID == childID }?.tabID
                    XCTAssertNotNil(childTabID)
                    var steered: [(tabID: UUID, text: String)] = []
                    children.test_submitUserTurnResultOverride = { text, tabID, _ in
                        steered.append((tabID, text))
                        return .submitted
                    }
                    let steer = try await call(
                        MCPWindowToolName.agentRun, ["op": "steer", "session_id": childID.uuidString, "message": "Task"], naming: window
                    )
                    children.test_submitUserTurnResultOverride = nil
                    XCTAssertEqual(steered.map(\.tabID), [childTabID], steer.rawJSON)
                    XCTAssertEqual(steered.map(\.text), ["Task"], steer.rawJSON)
                    XCTAssertFalse(steer.rawJSON.contains("\"isError\":true"), steer.rawJSON)
                    XCTAssertTrue(steer.rawJSON.contains(childID.uuidString), steer.rawJSON)
                }

                // `agent_run` starts nothing in a window that shows another project, whether or not that window has the
                // agent's workspace stored too.
                let manager = other.window.workspaceManager
                let projects = [own, other]
                @MainActor
                func state() throws -> [String] {
                    try manager.workspaces.flatMap(\.composeTabs).map {
                        "\($0.id) \(String(describing: $0.activeAgentSessionID)) \(other.window.agentModeViewModel.sessions[$0.id] != nil)"
                    } + projects.map { try git.runGit(["worktree", "list"], at: $0.rootURL) }
                }
                for hasAgentsWorkspace in [true, false] {
                    if !hasAgentsWorkspace {
                        manager.workspaces.removeAll { $0.id == own.workspaceID }
                        other.window.mcpServer.tabContextByConnectionID[agent.connectionID] = nil
                    }
                    let before = try state()
                    for worktree in [[:], ["worktree_create": true, "worktree_branch": "feature/child"]] as [[String: Any]] {
                        let start: [String: Any] = ["op": "start", "message": "Task", "model_id": model, "detach": true]
                        let refused = try await call(MCPWindowToolName.agentRun, start.merging(worktree) { $1 }, naming: elsewhere).rawJSON
                        XCTAssertTrue(refused.contains("only in a window that shows its own workspace"), refused)
                    }
                    XCTAssertEqual(try state(), before)
                }
            }
        }

        /// A sub-agent can't start or resume a session, in its own window or in another one. Neither can an agent whose
        /// own session can't be found.
        func testASubAgentStartsNoSessionInAnyWindow() async throws {
            try await withAgentBesideAnotherWindow(startsSessions: true) { fixture, agent, _ in
                let own = fixture.contextA
                let other = fixture.contextB
                let agents = own.window.agentModeViewModel
                let ownID = UUID()
                let model = AgentModelSelectionID(agentRaw: AgentProviderKind.cursor.rawValue, modelRaw: "grok-4.6").rawValue
                let starts: [(tool: String, arguments: [String: Any])] = [
                    (MCPWindowToolName.agentManage, ["op": "create_session", "model_id": model]),
                    (MCPWindowToolName.agentManage, ["op": "resume_session", "session_id": ownID.uuidString]),
                    (MCPWindowToolName.agentRun, ["op": "start", "message": "Task", "model_id": model, "detach": true])
                ]
                @MainActor
                func assertNoStart(_ refusal: String) async throws {
                    for context in [own, other] {
                        let tabs = context.window.promptManager.currentComposeTabs.map(\.id)
                        for (tool, arguments) in starts {
                            let reply = try await agent.callTool(
                                name: tool, arguments: arguments.merging(["_windowID": context.window.windowID]) { $1 }
                            ).rawJSON
                            XCTAssertTrue(reply.contains(refusal), reply)
                        }
                        XCTAssertEqual(context.window.promptManager.currentComposeTabs.map(\.id), tabs)
                    }
                }
                XCTAssertNil(agents.sessions[own.tabID]?.activeAgentSessionID)
                try await assertNoStart("to the active Agent Mode run")

                let session = await agents.ensureSessionReady(tabID: own.tabID)
                XCTAssertNotNil(agents.test_installPersistentSessionBinding(
                    sessionID: ownID, on: session, compareAndSetInWorkspaceID: own.workspaceID
                ))
                agents.applySpawnParentSessionID(UUID(), to: session, inheritWorktreeBindings: false)
                _ = try await agents.mcpActivateControlContext(
                    forTabID: own.tabID, sessionID: ownID, originatingConnectionID: nil
                )
                try await assertNoStart("Sub-agents cannot start additional agent runs")
            }
        }

        /// An agent steers, cancels, answers, stops and cleans up only sessions that it started, and those below
        /// them. Its own session isn't one of them.
        func testAnAgentControlsOnlySessionsBelowItsOwn() async throws {
            try await withAgentBesideAnotherWindow(startsSessions: true) { fixture, agent, _ in
                let own = fixture.contextA
                let agents = own.window.agentModeViewModel
                let ownID = await addAgentsSession(in: own)
                let unrelatedID = try await addSession(in: own).sessionID

                @MainActor
                func reply(_ tool: String, _ arguments: [String: Any]) async throws -> String {
                    try await MCPWindowTestSupport.toolResultText(
                        agent.callTool(name: tool, arguments: arguments.merging(["_rawJSON": true]) { $1 })
                    )
                }

                // The parent comes first, and deleting it cuts off its child.
                let deletedID = try await addSession(in: own, below: ownID).sessionID
                let deletedChildID = try await addSession(in: own, below: deletedID).sessionID
                // One chat below it is only saved, without a tab. Another one is open, and the call leaves it out.
                let savedID = UUID()
                let omitted = try await addSession(in: own, below: deletedID)
                let workspace = try XCTUnwrap(own.window.workspaceManager.activeWorkspace)
                for (sessionID, tabID) in [(savedID, UUID()), (omitted.sessionID, omitted.tabID)] {
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: tabID, name: "Saved chat",
                        parentSessionID: deletedID, isMCPOriginated: true
                    ), for: workspace)
                }
                agents.sessions.values.forEach { $0.isMCPOriginated = true }
                let cleanup = try await reply(MCPWindowToolName.agentManage, [
                    "op": "cleanup_sessions",
                    "session_ids": [deletedID, deletedChildID, savedID, unrelatedID, ownID].map(\.uuidString)
                ])
                let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(cleanup.utf8)) as? [String: Any], cleanup)
                let deleted = try XCTUnwrap(result["deleted_sessions"] as? [[String: Any]], cleanup)
                XCTAssertEqual(
                    deleted.map { $0["session_id"] as? String }, [deletedID, deletedChildID, savedID].map(\.uuidString), cleanup
                )
                let skipped = try XCTUnwrap(result["skipped_sessions"] as? [[String: Any]], cleanup)
                XCTAssertEqual(skipped.map { $0["session_id"] as? String }, [unrelatedID.uuidString, ownID.uuidString], cleanup)
                XCTAssertEqual(skipped.map { $0["reason"] as? String }, ["not_below_caller", "not_below_caller"], cleanup)
                XCTAssertEqual(agents.sessions[omitted.tabID]?.activeAgentSessionID, omitted.sessionID)
                XCTAssertTrue(own.window.promptManager.currentComposeTabs.contains { $0.id == omitted.tabID })
                let omittedChat = try await AgentSessionDataService.shared.loadAgentSession(id: omitted.sessionID, for: workspace)
                XCTAssertNotNil(omittedChat)

                let child = try await addSession(in: own, below: ownID)
                let grandchild = try await addSession(in: own, below: child.sessionID)
                var steeredTabIDs: [UUID] = []
                agents.test_submitUserTurnResultOverride = { _, tabID, _ in
                    steeredTabIDs.append(tabID)
                    return .submitted
                }
                let operations: [(tool: String, arguments: [String: Any])] = [
                    (MCPWindowToolName.agentRun, ["op": "steer", "message": "Task"]),
                    (MCPWindowToolName.agentRun, ["op": "respond", "interaction_id": UUID().uuidString, "response": "accept"]),
                    (MCPWindowToolName.agentRun, ["op": "cancel"]),
                    (MCPWindowToolName.agentManage, ["op": "stop_session"])
                ]
                let refusal = "only sessions that it started, and those below them"
                for (tool, arguments) in operations {
                    for (sessionID, isBelow) in [(unrelatedID, false), (ownID, false), (child.sessionID, true), (grandchild.sessionID, true)] {
                        let text = try await reply(tool, arguments.merging(["session_id": sessionID.uuidString]) { $1 })
                        XCTAssertEqual(text.contains(refusal), !isBelow, "\(arguments), below: \(isBelow): \(text)")
                    }
                }
                agents.test_submitUserTurnResultOverride = nil
                XCTAssertEqual(steeredTabIDs, [child.tabID, grandchild.tabID])

                // A child whose tab is open and whose chat hasn't loaded yet: only its file names the parent.
                let unloadedID = UUID()
                let unloadedTab = ComposeTabState(name: "Saved chat", activeAgentSessionID: unloadedID)
                _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                    id: unloadedID, workspaceID: workspace.id, composeTabID: unloadedTab.id, name: "Saved chat", parentSessionID: ownID
                ), for: workspace)
                let prompts = own.window.promptManager
                prompts.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                    prompts.currentComposeTabs + [unloadedTab], activeComposeTabID: prompts.activeComposeTabID
                )
                XCTAssertNil(agents.sessions[unloadedTab.id])
                let below = await agents.sessions([unloadedID, unrelatedID], below: ownID)
                XCTAssertEqual(below, [unloadedID])
            }
        }

        /// A handoff gives an agent the contents of a tab's selected files only for its own session and those below it.
        /// The transcript of every session stays readable.
        func testAnAgentsHandoffHasFileContentsOnlyOfItsOwnSessions() async throws {
            try await withAgentBesideAnotherWindow(startsSessions: true) { fixture, agent, _ in
                let own = fixture.contextA
                let agents = own.window.agentModeViewModel
                let ownID = await addAgentsSession(in: own)
                let unrelated = try await addSession(in: own)
                let child = try await addSession(in: own, below: ownID)
                for (session, isAllowed) in [(unrelated, false), (child, true), ((sessionID: ownID, tabID: own.tabID), true)] {
                    await own.window.promptManager.switchComposeTab(session.tabID)
                    XCTAssertEqual(agents.currentTabID, session.tabID)
                    _ = await own.window.selectionCoordinator.persistSelection(
                        StoredSelection(selectedPaths: [own.fileURL.path]),
                        for: WorkspaceSelectionIdentity(workspaceID: own.workspaceID, tabID: session.tabID),
                        source: .mcpTabContext,
                        mirrorToUIIfActive: true
                    )
                    let handoff: [String: Any] = ["op": "extract_handoff", "session_id": session.sessionID.uuidString]
                    let withFiles = try await MCPWindowTestSupport.toolResultText(agent.callTool(
                        name: MCPWindowToolName.agentManage, arguments: handoff.merging(["include_file_contents": true]) { $1 }
                    ))
                    XCTAssertEqual(withFiles.contains(own.sentinel), isAllowed, withFiles)
                    XCTAssertEqual(withFiles.contains("can include file contents only for its own session"), !isAllowed, withFiles)
                    let transcript = try await agent.callTool(name: MCPWindowToolName.agentManage, arguments: handoff).rawJSON
                    XCTAssertTrue(transcript.contains("forked_session"), transcript)
                    XCTAssertFalse(transcript.contains("\"isError\":true"), transcript)
                }
            }
        }

        /// An agent resumes sessions below its own, in any window. A resume of any other chat is refused before it
        /// changes anything, so an idle chat, a starting one and a running one all stay as they were.
        func testAnAgentResumesOnlySessionsBelowItsOwn() async throws {
            try await withAgentBesideAnotherWindow(startsSessions: true) { fixture, agent, _ in
                let own = fixture.contextA
                let ownID = await addAgentsSession(in: own)
                let model = AgentModelSelectionID(agentRaw: AgentProviderKind.cursor.rawValue, modelRaw: "grok-4.6").rawValue

                @MainActor
                func resume(_ sessionID: UUID, in context: PersistentMCPTestContext) async throws -> String {
                    try await agent.callTool(name: MCPWindowToolName.agentManage, arguments: [
                        "op": "resume_session", "session_id": sessionID.uuidString, "model_id": model,
                        "_windowID": context.window.windowID, "_rawJSON": true
                    ]).rawJSON
                }

                for context in [own, fixture.contextB] {
                    let child = try await addSession(in: context, below: ownID)
                    let grandchild = try await addSession(in: context, below: child.sessionID)
                    for (chat, parentID) in [(child, ownID), (grandchild, child.sessionID)] {
                        let text = try await resume(chat.sessionID, in: context)
                        XCTAssertFalse(text.contains("\"isError\":true"), text)
                        let session = try XCTUnwrap(context.window.agentModeViewModel.sessions[chat.tabID])
                        XCTAssertEqual(session.mcpControlContext?.sessionID, chat.sessionID, text)
                        XCTAssertEqual(session.parentSessionID, parentID)
                    }
                }

                let otherAgentID = try await addSession(in: own).sessionID
                let idle = try await addSession(in: own)
                let starting = try await addSession(in: own)
                let running = try await addSession(in: own)
                let othersChild = try await addSession(in: own, below: otherAgentID)
                let sessions = own.window.agentModeViewModel.sessions
                let ticket = try XCTUnwrap(sessions[starting.tabID]?.installStartupTicketIfAbsent())
                sessions[running.tabID]?.runState = .running
                for chat in [idle, starting, running, othersChild, (sessionID: ownID, tabID: own.tabID)] {
                    let session = try XCTUnwrap(sessions[chat.tabID])
                    session.autoEditEnabled = false
                    let (parentID, permissions) = (session.parentSessionID, session.permissionProfile)
                    let (runState, activation) = (session.runState, session.mcpControlActivationGeneration)
                    let text = try await resume(chat.sessionID, in: own)
                    XCTAssertTrue(text.contains("can resume only sessions that it started, and those below them"), text)
                    XCTAssertNil(session.mcpControlContext)
                    XCTAssertEqual(session.mcpControlActivationGeneration, activation)
                    XCTAssertEqual(session.permissionProfile, permissions)
                    XCTAssertFalse(session.autoEditEnabled)
                    XCTAssertEqual(session.parentSessionID, parentID)
                    XCTAssertEqual(session.runState, runState)
                }
                XCTAssertEqual(sessions[starting.tabID]?.isStartupTicketCurrent(ticket), true)
                ticket.resolve(.cancelled)
                sessions[running.tabID]?.runState = .idle
            }
        }

        /// Gives the agent of `withAgentBesideAnotherWindow` a session in its tab.
        private func addAgentsSession(in context: PersistentMCPTestContext) async -> UUID {
            let agents = context.window.agentModeViewModel
            let sessionID = UUID()
            let session = await agents.ensureSessionReady(tabID: context.tabID)
            XCTAssertNotNil(agents.test_installPersistentSessionBinding(
                sessionID: sessionID, on: session, compareAndSetInWorkspaceID: context.workspaceID
            ))
            return sessionID
        }

        /// Adds a session in a new tab, below `parentID` if there is one.
        private func addSession(
            in context: PersistentMCPTestContext, below parentID: UUID? = nil
        ) async throws -> (sessionID: UUID, tabID: UUID) {
            let agents = context.window.agentModeViewModel
            let target = try await agents.mcpResolveOrCreateSessionTarget(
                tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "Added",
                parentSessionID: parentID, expectedWorkspaceID: context.workspaceID
            )
            agents.mcpAcceptSessionTarget(target)
            return try (XCTUnwrap(target.sessionID), target.tabID)
        }

        /// Runs `body` with two windows that show different projects, and an agent whose run has the tab of `contextA`.
        /// As in the app, the other window has the agent's workspace stored too. With `startsSessions`, both windows can
        /// start sessions.
        private func withAgentBesideAnotherWindow(
            additionalTools: Set<String> = [],
            startsSessions: Bool = false,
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
                        if startsSessions {
                            context.window.agentModeViewModel.setAgentModeActive(true)
                            context.window.apiSettingsViewModel.isCursorConnected = true
                        }
                        try await MCPWindowTestSupport.activateWorkspace(context, reason: "WindowRoutedFileToolIntegrationTests")
                        let toolsEnabled = await context.window.mcpServer.setWindowToolsEnabled(true)
                        XCTAssertTrue(toolsEnabled)
                    }
                    if startsSessions {
                        for context in contexts {
                            try await MCPWindowTestSupport.waitForAgentStartReadiness(
                                of: context.window, workspaceID: context.workspaceID
                            )
                        }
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

        /// `git` and `manage_worktree` name the calling tab and its deleted worktree, also when the call names a
        /// repository. They change nothing, and `unbind` with `all` still works from such a tab.
        func testGitToolsNameTheDeletedWorktreeOfTheCallingTab() async throws {
            for owner in MissingWorktreeOwner.allCases {
                try await withWorktreeTab(ownedBy: owner) { fixture, tab, call in
                    // Connections from before the deletion: one bound to the tab and, for a session, its running agent's.
                    var connections: [PersistentMCPTestEndpoint] = []
                    @MainActor
                    func cleanup() async {
                        for connection in connections {
                            await MCPReadAutoSelectionRecoveryIntegrationTests.cleanupEndpoint(connection, manager: fixture.networkManager)
                        }
                    }
                    do {
                        let context = fixture.contextA
                        let agents = context.window.agentModeViewModel
                        let target = try await addSession(in: context).sessionID
                        for runID in owner == .agentSession ? [nil, UUID()] : [nil] {
                            let connection = try await MCPReadAutoSelectionRecoveryIntegrationTests.makeBoundEndpoint(
                                label: "before-deletion", fixture: fixture, agentModeRunID: runID
                            )
                            connections.append(connection)
                            if runID != nil {
                                // The first call of a run replaces its connection's binding and registration.
                                _ = try await connection.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                                await context.window.mcpServer.domainRoutingPublishTask?.value
                                let bound = context.window.mcpServer.tabContextByConnectionID[connection.connectionID]
                                XCTAssertEqual(bound?.runID, runID)
                            }
                        }
                        @MainActor
                        func statuses() async throws -> [String] {
                            let arguments: [String: Any] = ["op": "status", "_rawJSON": true]
                            var replies = try await [call(MCPWindowToolName.git, ["op": "status"])]
                            for connection in connections {
                                let response = try await connection.callTool(name: MCPWindowToolName.git, arguments: arguments)
                                try replies.append(MCPWindowTestSupport.toolResultText(response))
                            }
                            return replies
                        }
                        for status in try await statuses() {
                            let reply = try JSONDecoder().decode(ToolResultDTOs.GitToolReplyDTO.self, from: Data(status.utf8))
                            XCTAssertEqual(reply.status?.branch, "linked", "\(owner): \(status)")
                        }
                        let tabName = try XCTUnwrap(context.window.workspaceManager.composeTab(with: context.tabID)).name
                        let expected = MCPUnavailableWorktreeDiagnostic(
                            binding: tab.binding, routeContext: .init(tabName: tabName, windowID: context.window.windowID)
                        ).message
                        try FileManager.default.removeItem(atPath: tab.binding.worktreeRootPath)

                        let root = context.rootURL.path
                        let key = GitRepoDescriptor(rootURL: URL(fileURLWithPath: tab.binding.worktreeRootPath)).repoKey
                        let bind: [String: Any] = [
                            "op": "bind", "session_id": target.uuidString, "worktree_id": tab.replacementID
                        ]
                        let replies = try await statuses() + [
                            call(MCPWindowToolName.git, ["op": "status", "repo_root": root]),
                            call(MCPWindowToolName.git, ["op": "status", "repo_key": key]),
                            call(MCPWindowToolName.manageWorktree, bind.merging(["repo_root": root]) { $1 }),
                            call(MCPWindowToolName.manageWorktree, bind.merging(["repo_key": key]) { $1 })
                        ]
                        for reply in replies {
                            XCTAssertTrue(reply.contains(expected), "\(owner): \(reply)")
                            XCTAssertFalse(reply.contains(fixture.rootURL.path), "\(owner): \(reply)")
                        }
                        XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: target), [], "\(owner)")
                        XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: tab.sessionID), [tab.binding], "\(owner)")

                        let unbind = try await call(MCPWindowToolName.manageWorktree, [
                            "op": "unbind", "all": true, "session_id": tab.sessionID.uuidString
                        ])
                        XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: tab.sessionID), [], "\(owner): \(unbind)")
                        await cleanup()
                    } catch {
                        await cleanup()
                        throw error
                    }
                }
            }
        }

        /// While the calling tab's worktrees can't be read, `git` and `manage_worktree` ask for a retry and use no repository.
        func testGitToolsAskForARetryWhileTheCallingTabsWorktreesCannotBeRead() async throws {
            try await withWorktreeTab(ownedBy: .agentSession) { fixture, tab, call in
                let context = fixture.contextA
                let server = context.window.mcpServer
                let target = try await addSession(in: context).sessionID
                let previousProvider = server.agentWorktreeBindingStateProvider
                let previousResolver = server.agentWorktreeBindingStateResolver
                defer {
                    server.agentWorktreeBindingStateProvider = previousProvider
                    server.agentWorktreeBindingStateResolver = previousResolver
                }
                server.agentWorktreeBindingStateProvider = { _, _ in .unhydrated }
                server.agentWorktreeBindingStateResolver = { _, _ in .unhydrated }

                let root = context.rootURL.path
                let replies = try await [
                    call(MCPWindowToolName.git, ["op": "status"]),
                    call(MCPWindowToolName.git, ["op": "status", "repo_root": root]),
                    call(MCPWindowToolName.manageWorktree, [
                        "op": "bind", "session_id": target.uuidString, "repo_root": root, "worktree_id": tab.replacementID
                    ])
                ]
                for reply in replies {
                    XCTAssertTrue(reply.contains("Retryable worktree_scope_unavailable: The calling tab's worktrees can't be read"), reply)
                    XCTAssertFalse(reply.contains(fixture.rootURL.path), reply)
                }
                XCTAssertEqual(context.window.agentModeViewModel.worktreeBindings(forAgentSessionID: target), [])
            }
        }

        /// From a tab that reads a worktree, `bind` records the workspace's root and never the worktree's folder, and
        /// `unbind` finds that binding again.
        func testBindAndUnbindFromAWorktreeTabUseTheWorkspacesRoot() async throws {
            for owner in MissingWorktreeOwner.allCases {
                try await withWorktreeTab(ownedBy: owner) { fixture, tab, call in
                    let context = fixture.contextA
                    let agents = context.window.agentModeViewModel
                    let target = try await addSession(in: context).sessionID
                    let repositories: [[String: Any]] = [
                        [:], ["repo_root": context.rootURL.lastPathComponent], ["repo_root": context.rootURL.path],
                        ["repo_root": tab.binding.worktreeRootPath]
                    ]
                    for repository in repositories {
                        let selection = repository.merging(["session_id": target.uuidString]) { $1 }
                        let bind = try await call(MCPWindowToolName.manageWorktree, selection.merging([
                            "op": "bind", "worktree_id": tab.replacementID
                        ]) { $1 })
                        XCTAssertEqual(worktreeReply(bind)?.binding?.worktreeID, tab.replacementID, "\(owner), \(repository): \(bind)")
                        let bindings = agents.worktreeBindings(forAgentSessionID: target)
                        XCTAssertEqual(bindings.map(\.worktreeID), [tab.replacementID], "\(owner), \(repository)")
                        XCTAssertEqual(bindings.map(\.logicalRootPath), [tab.binding.logicalRootPath], "\(owner), \(repository)")

                        let unbind = try await call(MCPWindowToolName.manageWorktree, selection.merging(["op": "unbind"]) { $1 })
                        XCTAssertEqual(worktreeReply(unbind)?.binding?.worktreeID, tab.replacementID, "\(owner), \(repository): \(unbind)")
                        XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: target), [], "\(owner), \(repository)")
                    }
                }
            }
        }

        /// A refused change of a session's worktree says why, and not that it may have been applied. The session's
        /// bindings and the worktree's saved label and color stay as they were.
        func testARefusedWorktreeChangeSaysWhyAndChangesNothing() async throws {
            try await withWorktreeTab(ownedBy: .agentSession) { fixture, tab, call in
                let context = fixture.contextA
                let agents = context.window.agentModeViewModel
                let target = try await addSession(in: context)
                let session = try XCTUnwrap(agents.sessions[target.tabID])
                let selection: [String: Any] = ["session_id": target.sessionID.uuidString, "repo_root": context.rootURL.path]
                let setup = try await call(MCPWindowToolName.manageWorktree, selection.merging([
                    "op": "bind", "worktree_id": tab.replacementID
                ]) { $1 })
                let bound = session.worktreeBindings
                XCTAssertEqual(bound.map(\.worktreeID), [tab.replacementID], setup)
                let saved = try XCTUnwrap(savedIdentity(of: tab.binding))
                let unloadedRoot = fixture.rootURL.appendingPathComponent("unloaded").path
                let unloaded = AgentSessionWorktreeBinding(
                    id: "unloaded", repositoryID: "unloaded", repoKey: "unloaded", logicalRootPath: unloadedRoot,
                    worktreeID: "unloaded", worktreeRootPath: unloadedRoot, source: "test"
                )

                let bind: [String: Any] = [
                    "op": "bind", "worktree_id": tab.binding.worktreeID, "label": "Refused", "color": "#445566"
                ]
                let refusals: [(state: String, change: [String: Any], reason: String, arrange: @MainActor () -> Void)] = [
                    ("running agent", bind, "Stop the active Agent run", { session.runState = .running }),
                    ("running agent, unbind", ["op": "unbind"], "Stop the active Agent run", { session.runState = .running }),
                    ("another change", bind, "The thread changed while", { session.worktreeBindingTransitionInProgress = true }),
                    ("run that starts meanwhile", bind, "The thread changed while", {
                        agents.test_beforeWorktreeBindingCommit = { session.runState = .running }
                    }),
                    ("root that isn't loaded", bind, "worktree projection is unavailable", {
                        session.worktreeBindings = bound + [unloaded]
                    }),
                    ("invalid color", bind.merging(["color": "red"]) { $1 }, "color must be a valid #RRGGBB value", {})
                ]
                for refusal in refusals {
                    refusal.arrange()
                    let bindings = session.worktreeBindings
                    let reply = try await call(MCPWindowToolName.manageWorktree, selection.merging(refusal.change) { $1 })
                    XCTAssertTrue(reply.contains(refusal.reason), "\(refusal.state): \(reply)")
                    XCTAssertEqual(session.worktreeBindings, bindings, refusal.state)
                    XCTAssertEqual(savedIdentity(of: tab.binding), saved, refusal.state)

                    agents.test_beforeWorktreeBindingCommit = nil
                    session.runState = .idle
                    session.worktreeBindingTransitionInProgress = false
                    session.worktreeBindings = bound
                }

                // Each lookup of the calling tab's worktrees finds the session's worktree on another branch.
                let server = context.window.mcpServer
                let provider = try XCTUnwrap(server.agentWorktreeBindingStateProvider)
                defer { server.agentWorktreeBindingStateProvider = provider }
                server.agentWorktreeBindingStateProvider = { sessionID, tabID in
                    session.worktreeBindings = session.worktreeBindings.map { $0.updatingCheckout(branch: UUID().uuidString, head: nil) }
                    return provider(sessionID, tabID)
                }
                let reply = try await call(MCPWindowToolName.manageWorktree, selection.merging(["op": "unbind"]) { $1 })
                XCTAssertTrue(reply.contains("worktrees changed during the call"), reply)
                XCTAssertEqual(session.worktreeBindings.map(\.worktreeID), [tab.replacementID])
            }
        }

        /// `bind` with a new label and color stores them in the session's binding and as the worktree's saved ones.
        func testBindReplacesTheSavedLabelAndColorOfAWorktree() async throws {
            try await withWorktreeTab(ownedBy: .agentSession) { fixture, tab, call in
                let agents = fixture.contextA.window.agentModeViewModel
                XCTAssertEqual(savedIdentity(of: tab.binding)?.label, "Linked checkout")
                let session: [String: Any] = ["session_id": tab.sessionID.uuidString]
                _ = try await call(MCPWindowToolName.manageWorktree, session.merging(["op": "unbind", "all": true]) { $1 })
                let bind = try await call(MCPWindowToolName.manageWorktree, session.merging([
                    "op": "bind", "worktree_id": tab.binding.worktreeID, "label": "Renamed", "color": "#445566"
                ]) { $1 })
                let shown = worktreeReply(bind)?.worktree?.visual
                XCTAssertEqual([shown?.label, shown?.colorHex], ["Renamed", "#445566"], bind)
                let binding = try XCTUnwrap(agents.worktreeBindings(forAgentSessionID: tab.sessionID).first)
                XCTAssertEqual([binding.visualLabel, binding.visualColorHex], ["Renamed", "#445566"])
                let saved = savedIdentity(of: binding)
                XCTAssertEqual([saved?.label, saved?.colorHex], ["Renamed", "#445566"])
            }
        }

        /// Without a repository, `git` and `manage_worktree` use the calling tab's only worktree, or else the workspace's
        /// first root, which loads last here. A named root is its own checkout, also inside the root that has the worktree.
        func testGitToolsWithoutARepositoryUseTheTabsWorktreeOrTheFirstRoot() async throws {
            for owner in MissingWorktreeOwner.allCases {
                try await withWorktreeTab(ownedBy: owner, addingRoots: { git, project in
                    let roots = try Self.siblingRepositories(git)
                    let nested = project.appendingPathComponent("Nested")
                    try git.runGit(["worktree", "add", "-b", "nested", nested.path], at: roots[0])
                    return roots + [nested]
                }) { fixture, tab, call in
                    let context = fixture.contextA
                    let agents = context.window.agentModeViewModel
                    let target = try await addSession(in: context).sessionID
                    @MainActor
                    func create(_ branch: String, _ more: [String: Any] = [:]) async throws -> String {
                        try await call(MCPWindowToolName.manageWorktree, more.merging([
                            "op": "create", "branch": branch, "allow_external_path": true,
                            "path": fixture.rootURL.appendingPathComponent(branch).path
                        ]) { $1 })
                    }

                    for (repoRoot, expected) in [
                        (nil, "linked"), ("@main", "main"), ("alpha", "alpha-main"), ("alpha@main", "alpha-main"),
                        (tab.addedRoots[2].path, "nested")
                    ] {
                        let branch = try await branch(repoRoot.map { ["repo_root": $0] } ?? [:], call)
                        XCTAssertEqual(branch, expected, "\(owner), \(repoRoot ?? "nothing named")")
                    }
                    let list = try await call(MCPWindowToolName.manageWorktree, ["op": "list"])
                    XCTAssertEqual(worktreeReply(list)?.repository?.repositoryID, tab.binding.repositoryID, "\(owner): \(list)")
                    let created = try await create("from-worktree", ["bind": true, "session_id": target.uuidString])
                    XCTAssertEqual(worktreeReply(created)?.repository?.repositoryID, tab.binding.repositoryID, "\(owner): \(created)")
                    let bindings = agents.worktreeBindings(forAgentSessionID: target)
                    XCTAssertEqual(bindings.map(\.logicalRootPath), [tab.binding.logicalRootPath], "\(owner): \(created)")

                    guard owner == .agentSession else { return }
                    _ = try await call(MCPWindowToolName.manageWorktree, [
                        "op": "unbind", "all": true, "session_id": tab.sessionID.uuidString
                    ])
                    let alpha = tab.addedRoots[0]
                    for repository in [[:], ["repo_root": "@current"]] {
                        let branch = try await branch(repository, call)
                        XCTAssertEqual(branch, "alpha-main", "\(repository)")
                    }
                    let firstRootsList = try await call(MCPWindowToolName.manageWorktree, ["op": "list"])
                    XCTAssertEqual(worktreeReply(firstRootsList)?.repository?.rootPath, alpha.path, firstRootsList)
                    let createdInFirstRoot = try await create("from-first-root")
                    let worktrees = try tab.git.runGit(["worktree", "list"], at: alpha)
                    XCTAssertTrue(worktrees.contains("[from-first-root]"), createdInFirstRoot)
                }
            }
        }

        /// From a tab with two worktrees, a call that depends on a default is refused before it changes anything. A call
        /// that names a repository or a worktree works, also for a root that has the name of a worktree's folder.
        func testATabWithSeveralWorktreesHasNoDefaultRepository() async throws {
            try await withWorktreeTab(ownedBy: .agentSession, addingRoots: { git, _ in
                try Self.siblingRepositories(git) + [git.makeRepository(named: "other/alpha-linked", files: ["o.txt": "o"])]
            }) { fixture, tab, call in
                let context = fixture.contextA
                let agents = context.window.agentModeViewModel
                let alpha = tab.addedRoots[0]
                let setup = try await call(MCPWindowToolName.manageWorktree, [
                    "op": "bind", "session_id": tab.sessionID.uuidString, "repo_root": "alpha", "worktree": "@branch:alpha-linked"
                ])
                let bound = agents.worktreeBindings(forAgentSessionID: tab.sessionID)
                XCTAssertEqual(bound.map(\.logicalRootPath), [tab.binding.logicalRootPath, alpha.path], setup)
                let keys = bound.map { GitRepoDescriptor(rootURL: URL(fileURLWithPath: $0.worktreeRootPath)).repoKey }
                let targetID = try await addSession(in: context).sessionID
                let target: [String: Any] = ["session_id": targetID.uuidString]

                let worktrees = try [alpha, context.rootURL].map { try tab.git.runGit(["worktree", "list"], at: $0) }
                let path = fixture.rootURL.appendingPathComponent("refused").path
                let refusal = "This tab has worktrees for 2 workspace roots, so it has no default repository: alpha (repo_key "
                    + "\(keys[1])), \(context.rootURL.lastPathComponent) (repo_key \(keys[0])). Pass repo_root with a root's name, "
                    + "pass repo_key, or name a worktree with @id:<worktree_id> or @branch:<branch>. @main, @current, and @wt need "
                    + "a default repository."
                let replies = try await [
                    call(MCPWindowToolName.git, ["op": "status"]),
                    call(MCPWindowToolName.git, ["op": "status", "repo_root": "@main"]),
                    call(MCPWindowToolName.manageWorktree, ["op": "list"]),
                    call(MCPWindowToolName.manageWorktree, ["op": "create", "path": path, "allow_external_path": true]),
                    call(MCPWindowToolName.manageWorktree, target.merging(["op": "bind", "worktree": "@main"]) { $1 }),
                    call(MCPWindowToolName.manageWorktree, ["op": "unbind"])
                ]
                for reply in replies {
                    XCTAssertTrue(reply.contains(refusal), reply)
                    XCTAssertFalse(reply.contains(fixture.rootURL.path), reply)
                }
                XCTAssertEqual(try [alpha, context.rootURL].map { try tab.git.runGit(["worktree", "list"], at: $0) }, worktrees)
                XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: tab.sessionID), bound)
                XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: targetID), [])

                for (repository, expected) in [
                    (["repo_key": keys[1]], "alpha-linked"), (["repo_root": "beta"], "beta-main"), (["repo_root": "alpha-linked"], "main"),
                    (["repo_root": "@id:\(tab.replacementID)"], "replacement")
                ] {
                    let branch = try await branch(repository, call)
                    XCTAssertEqual(branch, expected, "\(repository)")
                }
                let bind = try await call(
                    MCPWindowToolName.manageWorktree, target.merging(["op": "bind", "worktree_id": tab.replacementID]) { $1 }
                )
                let bindings = agents.worktreeBindings(forAgentSessionID: targetID)
                XCTAssertEqual(bindings.map(\.logicalRootPath), [tab.binding.logicalRootPath], bind)
                let unbind = try await call(
                    MCPWindowToolName.manageWorktree, target.merging(["op": "unbind", "worktree_id": tab.replacementID]) { $1 }
                )
                XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: targetID), [], unbind)
            }
        }

        /// A worktree that is named without a repository is bound under the root of its own repository, and never under
        /// the root of another one that the call names. The folder of the calling tab's worktree names the root that it
        /// replaces, also with another root inside that folder.
        func testBindUsesTheRootOfTheWorktreesOwnRepository() async throws {
            try await withWorktreeTab(ownedBy: .agentSession, addingRoots: { git, _ in
                try Self.siblingRepositories(git) + [git.sandbox.appendingPathComponent("linked/Sources")]
            }) { fixture, tab, call in
                let context = fixture.contextA
                let agents = context.window.agentModeViewModel
                for specifier in ["", "@main"] {
                    let byFolder = try await call(MCPWindowToolName.manageWorktree, [
                        "op": "bind", "session_id": addSession(in: context).sessionID.uuidString, "worktree_id": tab.replacementID,
                        "repo_root": tab.binding.worktreeRootPath + specifier
                    ])
                    XCTAssertEqual(worktreeReply(byFolder)?.binding?.logicalRootPath, context.rootURL.path, byFolder)
                }
                _ = try await call(MCPWindowToolName.manageWorktree, [
                    "op": "unbind", "all": true, "session_id": tab.sessionID.uuidString
                ])
                let (alpha, beta) = (tab.addedRoots[0], tab.addedRoots[1])
                let betasWorktrees = try await VCSService.shared.listGitWorktrees(at: beta)
                let worktree = try XCTUnwrap(betasWorktrees.first { $0.branch == "beta-linked" })
                let target = try await addSession(in: context).sessionID
                let bind: [String: Any] = ["op": "bind", "session_id": target.uuidString, "worktree_id": worktree.worktreeID]

                for repository in [["repo_root": "alpha"], ["repo_key": GitRepoDescriptor(rootURL: alpha).repoKey]] {
                    let reply = try await call(MCPWindowToolName.manageWorktree, bind.merging(repository) { $1 })
                    XCTAssertTrue(reply.contains(
                        "Worktree 'beta-linked' belongs to another repository than the one that repo_root or repo_key names. "
                            + "Nothing was changed. Name a worktree of that repository, or leave out repo_root and repo_key."
                    ), "\(repository): \(reply)")
                    XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: target), [], "\(repository)")
                }
                let reply = try await call(MCPWindowToolName.manageWorktree, bind)
                let bindings = agents.worktreeBindings(forAgentSessionID: target)
                XCTAssertEqual(bindings.map(\.logicalRootPath), [beta.path], reply)
                XCTAssertEqual(bindings.map(\.worktreeID), [worktree.worktreeID], reply)

                // Another repository has taken the folder where Git still expects the worktree.
                try FileManager.default.removeItem(atPath: worktree.path)
                let unrelated = try tab.git.makeRepository(named: "beta-linked", files: ["u.txt": "u"])
                XCTAssertEqual(unrelated.path, worktree.path)
                let stale = try await call(MCPWindowToolName.manageWorktree, [
                    "op": "create", "repo_root": "beta@main:beta-linked", "branch": "stale",
                    "path": fixture.rootURL.appendingPathComponent("stale").path, "allow_external_path": true
                ])
                XCTAssertTrue(stale.contains("Resolved repository is not attached to a visible workspace root."), stale)
                XCTAssertEqual(try tab.git.runGit(["branch", "--list", "stale"], at: unrelated), "")
            }
        }

        /// One repository is loaded as two checkouts, and the other one as a folder and its subfolder. A change that is
        /// recorded under a root needs `repo_root` then, and `show` doesn't.
        func testARepositoryUnderSeveralRootsNeedsTheNameOfTheRoot() async throws {
            try await withWorktreeTab(ownedBy: .agentSession, addingRoots: { git, project in
                let alpha = try Self.siblingRepositories(git)[0]
                try git.runGit(["worktree", "add", "-b", "alpha-other", git.sandbox.appendingPathComponent("alpha-other").path], at: alpha)
                return [git.sandbox.appendingPathComponent("alpha-linked"), alpha, project.appendingPathComponent("Sources")]
            }) { fixture, tab, call in
                let context = fixture.contextA
                let agents = context.window.agentModeViewModel
                let (linked, alpha, subfolder) = (tab.addedRoots[0], tab.addedRoots[1], tab.addedRoots[2])
                let alphasWorktrees = try await VCSService.shared.listGitWorktrees(at: alpha)
                let worktreeID = try XCTUnwrap(alphasWorktrees.first { $0.branch == "alpha-other" }).worktreeID
                let mainCheckoutID = try XCTUnwrap(alphasWorktrees.first(where: \.isMain)).worktreeID
                let target = try await addSession(in: context).sessionID
                let bind: [String: Any] = ["op": "bind", "session_id": target.uuidString, "worktree_id": worktreeID]
                let key = GitRepoDescriptor(rootURL: alpha).repoKey
                let path = fixture.rootURL.appendingPathComponent("refused").path

                @MainActor
                func assertRefused(_ roots: String, _ arguments: [String: Any]) async throws {
                    let reply = try await call(MCPWindowToolName.manageWorktree, arguments)
                    XCTAssertTrue(reply.contains(
                        "This repository is loaded under 2 workspace roots: \(roots). "
                            + "Pass repo_root with the name or path of the root to use."
                    ), "\(arguments): \(reply)")
                    XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: target), [], "\(arguments)")
                }
                try await assertRefused("alpha-linked, alpha", bind)
                try await assertRefused("alpha, alpha-linked", bind.merging(["repo_key": key]) { $1 })
                try await assertRefused("alpha-linked, alpha", bind.merging(["op": "unbind"]) { $1 })
                try await assertRefused("alpha-linked, alpha", ["op": "show", "worktree_id": worktreeID, "persist_visuals": true])
                try await assertRefused("alpha, alpha-linked", [
                    "op": "create", "bind": true, "session_id": target.uuidString, "repo_key": key,
                    "path": path, "allow_external_path": true
                ])
                XCTAssertFalse(FileManager.default.fileExists(atPath: path))
                try await assertRefused("Sources, context-a", bind.merging(["worktree_id": tab.replacementID]) { $1 })

                let show = try await call(MCPWindowToolName.manageWorktree, ["op": "show", "worktree_id": worktreeID])
                XCTAssertEqual(worktreeReply(show)?.worktree?.branch, "alpha-other", show)
                let showSecondCheckout = try await call(MCPWindowToolName.manageWorktree, ["op": "show", "worktree_id": mainCheckoutID])
                XCTAssertEqual(worktreeReply(showSecondCheckout)?.repository?.rootPath, alpha.path, showSecondCheckout)
                let create = try await call(MCPWindowToolName.manageWorktree, [
                    "op": "create", "repo_key": key, "branch": "unbound", "path": path, "allow_external_path": true
                ])
                XCTAssertEqual(worktreeReply(create)?.createdWorktree?.branch, "unbound", create)
                let notLoaded = try XCTUnwrap(alphasWorktrees.first { $0.branch == "alpha-other" }).path
                for (repoRoot, expected) in [("alpha", alpha), (notLoaded + "@main", alpha), (linked.path, linked)] {
                    let reply = try await call(MCPWindowToolName.manageWorktree, bind.merging(["repo_root": repoRoot]) { $1 })
                    XCTAssertEqual(worktreeReply(reply)?.binding?.logicalRootPath, expected.path, "\(repoRoot): \(reply)")
                }

                // The key alone is enough to unbind only while one of the roots has a binding, whichever that is.
                let unbind: [String: Any] = ["op": "unbind", "session_id": target.uuidString]
                let ambiguous = try await call(MCPWindowToolName.manageWorktree, unbind.merging(["repo_key": key]) { $1 })
                XCTAssertTrue(ambiguous.contains("This repository is loaded under 2 workspace roots"), ambiguous)
                XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: target).count, 2)
                _ = try await call(MCPWindowToolName.manageWorktree, unbind.merging(["repo_root": "alpha"]) { $1 })
                let byKey = try await call(MCPWindowToolName.manageWorktree, unbind.merging(["repo_key": key]) { $1 })
                XCTAssertEqual(worktreeReply(byKey)?.binding?.logicalRootPath, linked.path, byKey)

                // Without the worktree, the project and its subfolder are the same checkout. A path can be inside both.
                for sessionID in [tab.sessionID, target] {
                    _ = try await call(MCPWindowToolName.manageWorktree, ["op": "unbind", "all": true, "session_id": sessionID.uuidString])
                }
                let project = context.rootURL
                let bindReplacement = bind.merging(["worktree_id": tab.replacementID]) { $1 }
                try await assertRefused("Sources, context-a", bindReplacement.merging([
                    "repo_root": subfolder.appendingPathComponent("Inner").path
                ]) { $1 })
                for repoRoot in [project.lastPathComponent, project.appendingPathComponent("Docs").path] {
                    let reply = try await call(MCPWindowToolName.manageWorktree, bindReplacement.merging(["repo_root": repoRoot]) { $1 })
                    XCTAssertEqual(worktreeReply(reply)?.binding?.logicalRootPath, project.path, "\(repoRoot): \(reply)")
                }

                // Both roots read the same worktree now, and it still stands for two roots.
                _ = try await call(MCPWindowToolName.manageWorktree, ["op": "unbind", "all": true, "session_id": target.uuidString])
                for repoRoot in ["context-a", "Sources"] {
                    _ = try await call(MCPWindowToolName.manageWorktree, bindReplacement.merging([
                        "session_id": tab.sessionID.uuidString, "repo_root": repoRoot
                    ]) { $1 })
                }
                XCTAssertEqual(agents.worktreeBindings(forAgentSessionID: tab.sessionID).map(\.worktreeID), [tab.replacementID, tab.replacementID])
                try await assertRefused("Sources, context-a", bind.merging(["worktree_id": tab.binding.worktreeID]) { $1 })
            }
        }

        /// Repositories `alpha` and `beta`, on `alpha-main` and `beta-main`, each with a worktree on `<name>-linked`.
        private static func siblingRepositories(_ git: ReviewGitRepositoryFixture) throws -> [URL] {
            try ["alpha", "beta"].map { name in
                let root = try git.makeRepository(named: name, files: ["\(name).txt": name])
                try git.runGit(["branch", "-m", "\(name)-main"], at: root)
                try git.runGit(["worktree", "add", "-b", "\(name)-linked", git.sandbox.appendingPathComponent("\(name)-linked").path], at: root)
                return root
            }
        }

        /// The branch that `git` `status` reports for `repository`, or the text of its refusal.
        private func branch(
            _ repository: [String: Any], _ call: @MainActor (String, [String: Any]) async throws -> String
        ) async throws -> String? {
            let text = try await call(MCPWindowToolName.git, repository.merging(["op": "status"]) { $1 })
            guard let reply = try? JSONDecoder().decode(ToolResultDTOs.GitToolReplyDTO.self, from: Data(text.utf8)) else { return text }
            return reply.status?.branch
        }

        /// The reply of a successful `manage_worktree` call, or nil for an error's text.
        private func worktreeReply(_ text: String) -> ToolResultDTOs.ManageWorktreeReplyDTO? {
            try? JSONDecoder().decode(ToolResultDTOs.ManageWorktreeReplyDTO.self, from: Data(text.utf8))
        }

        private func savedIdentity(of binding: AgentSessionWorktreeBinding) -> WorktreeVisualIdentity? {
            GlobalSettingsStore.shared.worktreeVisualIdentity(repositoryID: binding.repositoryID, worktreeID: binding.worktreeID)
        }

        /// The worktree that the front tab of `withWorktreeTab` reads, the session that has it bound, and another
        /// worktree of the same repository.
        private struct WorktreeTab {
            let binding: AgentSessionWorktreeBinding
            let sessionID: UUID
            let replacementID: String
            let git: ReviewGitRepositoryFixture
            let addedRoots: [URL]
        }

        /// Runs `body` with a front tab that reads a linked worktree, through its Agent session or as the tab's own.
        /// `call` sends a tool call that names only the window. The workspace lists the added roots before its project
        /// and loads them after it, the last one first.
        private func withWorktreeTab(
            ownedBy owner: MissingWorktreeOwner,
            addingRoots makeRoots: (_ git: ReviewGitRepositoryFixture, _ project: URL) throws -> [URL] = { _, _ in [] },
            _ body: @MainActor (
                _ fixture: PersistentMCPTestFixture,
                _ tab: WorktreeTab,
                _ call: @MainActor (_ tool: String, _ arguments: [String: Any]) async throws -> String
            ) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let window = context.window
                @MainActor
                func cleanup() async {
                    _ = await window.mcpServer.setWindowToolsEnabled(false)
                    await fixture.cleanup()
                }
                do {
                    let git = try ReviewGitRepositoryFixture(name: "linked-worktrees", parentDirectory: fixture.rootURL)
                    try git.initializeRepository(at: context.rootURL)
                    try git.runGit(["add", "-A"], at: context.rootURL)
                    try git.commit("Initial commit", at: context.rootURL)
                    for branch in ["linked", "replacement"] {
                        try git.runGit(["worktree", "add", "-b", branch, git.sandbox.appendingPathComponent(branch).path], at: context.rootURL)
                    }
                    let addedRoots = try makeRoots(git, context.rootURL)
                    for root in addedRoots.reversed() {
                        _ = try await WorkspaceRootLoadTestSupport.loadRootMatchingCurrentFileSystemSettings(in: window, path: root.path)
                    }
                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
                    window.workspaceManager.workspaces[index].repoPaths = (addedRoots + [context.rootURL]).map(\.path)
                    try await fixture.registerDomainWorkspace(context)
                    window.agentModeViewModel.setAgentModeActive(true)
                    try await MCPWindowTestSupport.activateWorkspace(context, reason: "WindowRoutedFileToolIntegrationTests")
                    let loadedRoots = await window.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
                    XCTAssertEqual(loadedRoots.map(\.fullPath), ([context.rootURL] + addedRoots.reversed()).map(\.path))
                    let toolsEnabled = await window.mcpServer.setWindowToolsEnabled(true)
                    XCTAssertTrue(toolsEnabled)
                    try await MCPWindowTestSupport.waitForAgentStartReadiness(of: window, workspaceID: context.workspaceID)
                    let endpoint = try fixture.endpointA()
                    await fixture.networkManager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: .verified(processID: Int(getpid()), fingerprint: "test:verified:worktree")
                    )
                    let worktrees = try await VCSService.shared.listGitWorktrees(at: context.rootURL)
                    let replacement = try XCTUnwrap(worktrees.first { $0.branch == "replacement" })

                    @MainActor
                    func call(_ tool: String, _ arguments: [String: Any]) async throws -> String {
                        let arguments = arguments.merging(["_windowID": window.windowID, "_rawJSON": true]) { $1 }
                        return try await MCPWindowTestSupport.toolResultText(endpoint.callTool(name: tool, arguments: arguments))
                    }
                    let sessionID = switch owner {
                    case .agentSession: await addAgentsSession(in: context)
                    case .tab: try await addSession(in: context).sessionID
                    }
                    let setup = try await call(MCPWindowToolName.manageWorktree, [
                        "op": "bind", "session_id": sessionID.uuidString, "worktree": "@branch:linked", "label": "Linked checkout",
                        "repo_root": context.rootURL.lastPathComponent
                    ])
                    let binding = try XCTUnwrap(
                        window.agentModeViewModel.worktreeBindings(forAgentSessionID: sessionID).first, setup
                    )
                    if owner == .tab {
                        let manager = window.workspaceManager
                        let workspace = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == context.workspaceID })
                        let tab = try XCTUnwrap(manager.workspaces[workspace].composeTabs.firstIndex { $0.id == context.tabID })
                        manager.workspaces[workspace].composeTabs[tab].worktreeScope = .bound([binding])
                    }
                    try await body(
                        fixture,
                        WorktreeTab(
                            binding: binding, sessionID: sessionID, replacementID: replacement.worktreeID,
                            git: git, addedRoots: addedRoots
                        ),
                        call
                    )
                    await cleanup()
                } catch {
                    await cleanup()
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
