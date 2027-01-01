import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    /// `agent_run` starts sent from a tab that works in a worktree, or by the agent in such a tab. They run through
    /// the window's own tool service; only the hand-off to a provider is replaced.
    @MainActor
    final class AgentRunStartFromTabWorktreeTests: XCTestCase {
        private struct Fixture {
            let window: WindowState
            let tabID: UUID
            let root: URL
            let worktree: URL
            let binding: AgentSessionWorktreeBinding
        }

        private var repositories: [ReviewGitRepositoryFixture] = []
        /// The folder each accepted start would run in, by its message.
        private var folders: [String: URL] = [:]
        /// The messages of accepted starts handed to a provider.
        private var dispatchedMessages: [String] = []
        private var worktreeLoadCount = 0

        func testMissingWorktreeRefusalNamesArgumentsThatStart() async throws {
            for owner in MissingWorktreeOwner.allCases {
                let fixture = try await makeFixture(owner: owner)
                let other = try addWorktree("other", to: fixture.root)
                try FileManager.default.removeItem(at: fixture.worktree)
                let tabs = fixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.id)

                let refusal = try await refusal(of: "default \(owner)", in: fixture)

                guard case let .invalidParams(text?) = refusal else {
                    return XCTFail("\(owner): expected a refusal that isn't retryable, got \(refusal)")
                }
                let tabName = try XCTUnwrap(fixture.window.workspaceManager.composeTabName(with: fixture.tabID))
                let missing = MCPUnavailableWorktreeDiagnostic(
                    binding: fixture.binding,
                    routeContext: .init(tabName: tabName, windowID: fixture.window.windowID)
                )
                XCTAssertTrue(text.hasPrefix(missing.summary), text)
                XCTAssertTrue(text.contains("inherit_worktree=false") && text.contains("worktree=<selector>"), text)
                XCTAssertFalse(text.contains(fixture.root.path) || text.contains(fixture.worktree.path), text)
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.id), tabs, "\(owner)")

                try await start("own checkout \(owner)", in: fixture, ["inherit_worktree": .bool(false)])
                XCTAssertEqual(folders["own checkout \(owner)"], fixture.root)
                try await start("other worktree \(owner)", in: fixture, ["worktree": .string("@branch:other")])
                XCTAssertEqual(folders["other worktree \(owner)"], other)
            }
        }

        /// Git doesn't create a branch twice, so a refused start that left its branch behind would block the corrected one.
        func testRefusedModelParameterLeavesNothingThatBlocksTheCorrectedStart() async throws {
            let fixture = try await makeFixture(owner: .agentSession)
            let git = try XCTUnwrap(repositories.last)
            func worktreesAndBranches() throws -> [String] {
                try [["worktree", "list", "--porcelain"], ["for-each-ref", "refs/heads"]].map { try git.runGit($0, at: fixture.root) }
            }
            let gitBefore = try worktreesAndBranches()
            let tabsBefore = tabsAndSessions(in: fixture.window)
            var arguments: [String: Value] = [
                "worktree_create": true,
                "worktree_branch": "feature/retry",
                "model_parameters": [["config_id": "effort", "value": "maximum"]]
            ]

            guard case let .invalidParams(reason) = try await refusal(of: "wrong value", in: fixture, arguments) else {
                return XCTFail("Expected a refusal of the parameter")
            }
            XCTAssertEqual(
                reason, "Unknown value 'maximum' for model parameter 'effort'. Allowed values: low, medium, high, xhigh."
            )
            XCTAssertEqual(try worktreesAndBranches(), gitBefore)
            XCTAssertEqual(tabsAndSessions(in: fixture.window), tabsBefore)

            arguments["model_parameters"] = [["config_id": "effort", "value": "high"]]
            try await start("corrected", in: fixture, arguments)
            let folder = try XCTUnwrap(folders["corrected"])
            XCTAssertEqual(try git.runGit(["branch", "--show-current"], at: folder), "feature/retry\n")
        }

        /// The second start arrives while the first one still loads the worktree of the tab that sent both.
        func testOverlappingStartsShareTheFirstLoadOfTheWorktree() async throws {
            let fixture = try await makeFixture(owner: .agentSession)
            let store = fixture.window.promptManager.workspaceFileContextStore
            let firstLoads = expectation(description: "The first start loads the worktree")
            let secondWaits = expectation(description: "The second start waits for that load")
            secondWaits.assertForOverFulfill = false
            let worktree = fixture.worktree
            let parent = try XCTUnwrap(fixture.window.agentModeViewModel.sessions[fixture.tabID]?.activeAgentSessionID)
            await store.setSessionWorktreeLookupDidQueueHandler { owner, paths in
                if owner == parent, paths.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath() }) == [worktree] {
                    secondWaits.fulfill()
                }
            }
            await store.setRootLoadWillStartHandler { path in
                guard URL(fileURLWithPath: path).resolvingSymlinksInPath() == worktree else { return }
                await self.holdFirstLoad(reporting: firstLoads, until: secondWaits)
            }
            let first = Task { @MainActor in await self.result(of: "first", in: fixture) }
            await fulfillment(of: [firstLoads], timeout: 10)
            let second = Task { @MainActor in await self.result(of: "second", in: fixture) }
            let bothEnd = expectation(description: "Both starts end")
            Task {
                _ = await (first.value, second.value)
                bothEnd.fulfill()
            }
            guard await XCTWaiter.fulfillment(of: [bothEnd], timeout: 30) == .completed else {
                return XCTFail("A start didn't end")
            }

            let results = await [("first", first.value), ("second", second.value)]
            var children: Set<String> = []
            for (message, result) in results {
                switch result {
                case let .success(reply):
                    let child = reply.objectValue?["session"]?.objectValue?["id"]?.stringValue
                    try children.insert(XCTUnwrap(child, "\(message): \(reply)"))
                case let .failure(error):
                    XCTFail("\(message): \(error)")
                }
                XCTAssertEqual(folders[message], fixture.worktree, message)
            }
            XCTAssertEqual(children.count, 2)
            XCTAssertEqual(dispatchedMessages.sorted(), ["first", "second"])
            XCTAssertEqual(worktreeLoadCount, 1)
        }

        func testStartFromATabWithItsOwnWorktreeNamesHowToRunThere() async throws {
            let fixture = try await makeFixture(owner: .tab)
            let text = try await String(describing: refusal(of: "default", in: fixture))
            let selector = try XCTUnwrap(text.firstMatch(of: #/worktree=(@id:[\w-]+)/#)?.1, text)

            try await start("named worktree", in: fixture, ["worktree": .string(String(selector))])
            XCTAssertEqual(folders["named worktree"], fixture.worktree)
            try await start("own checkout", in: fixture, ["inherit_worktree": .bool(false)])
            XCTAssertEqual(folders["own checkout"], fixture.root)
        }

        /// A start binds only worktrees of the workspace's first root, and not every worktree if that root
        /// is a subfolder of its repository.
        func testRefusalLeavesOutAWorktreeThatAStartCannotBind() async throws {
            let cases: [(firstRoot: String?, subfolder: String?)] = [(nil, "Sources"), ("first", "Sources"), ("first", nil)]
            for (firstRoot, subfolder) in cases {
                let name = "first root \(firstRoot ?? "-"), subfolder \(subfolder ?? "-")"
                let fixture = try await makeFixture(owner: .tab, firstRoot: firstRoot, subfolder: subfolder)
                guard case let .invalidParams(text?) = try await refusal(of: name, in: fixture) else {
                    return XCTFail("\(name): expected a refusal that isn't retryable")
                }
                let onlyOwnCheckout = "No agent was started. "
                    + "To start in the workspace's own checkout, pass inherit_worktree=false."
                XCTAssertTrue(text.hasSuffix(onlyOwnCheckout), text)

                try FileManager.default.removeItem(at: fixture.worktree)
                let missing = try await String(describing: refusal(of: "missing, \(name)", in: fixture))
                XCTAssertEqual(missing.contains(" worktree=<selector>"), firstRoot != nil, missing)
            }
        }

        func testStartFromATabThatClosesMeanwhileAsksForARetry() async throws {
            let closing = try await makeFixture(owner: .tab)
            await closing.window.promptManager.workspaceFileContextStore.setRootLoadWillStartHandler { _ in
                await self.close(closing)
            }
            try await assertAsksForARetry(refusal(of: "closes during the start", in: closing))

            let closed = try await makeFixture(owner: .tab)
            let connectionID = try bindConnection(to: closed)
            close(closed)
            try await assertAsksForARetry(refusal(of: "closed, still bound", in: closed, connectionID: connectionID))
        }

        func testStartOverAConnectionWithAnOldCopyOfTheTabAsksForARetry() async throws {
            let fixture = try await makeFixture(owner: .agentSession)
            let connectionID = try bindConnection(to: fixture)
            fixture.window.mcpServer.tabContextByConnectionID[connectionID]?.applyFileToolLookupSource(
                AgentWorkspaceLookupContextSource(activeAgentSessionID: nil, worktreeBindingState: .notApplicable)
            )

            try await assertAsksForARetry(refusal(of: "old copy", in: fixture, connectionID: connectionID))
        }

        /// An agent's child has the agent's session as its parent and works in the agent's worktree, also in a second
        /// window that shows the agent's workspace. A refused start leaves the window as it was.
        func testAnAgentsChildHasItsParentAndWorktreeInBothWindows() async throws {
            let agent = try await makeFixture(owner: .agentSession)
            let run = await seedRun(in: agent)
            let agentID = try XCTUnwrap(agent.window.agentModeViewModel.sessions[agent.tabID]?.activeAgentSessionID)

            @MainActor
            func assertStartsAChild(_ message: String, in window: WindowState) async throws {
                let fixture = Fixture(
                    window: window, tabID: agent.tabID, root: agent.root, worktree: agent.worktree, binding: agent.binding
                )
                let before = tabsAndSessions(in: window)
                do {
                    try await start(message, in: fixture, ["model_id": .string("unknown")], connectionID: run.connectionID, purpose: .agentModeRun)
                    XCTFail("\(message): expected a refusal")
                } catch {
                    XCTAssertTrue(String(describing: error).contains("Unknown model_id"), "\(message): \(error)")
                }
                XCTAssertEqual(tabsAndSessions(in: window), before, message)

                let reply = try await start(message, in: fixture, connectionID: run.connectionID, purpose: .agentModeRun)
                let child = reply.objectValue?["session"]?.objectValue
                XCTAssertEqual(child?["parent_session_id"], .string(agentID.uuidString), "\(message): \(reply)")
                XCTAssertEqual(folders[message], agent.worktree, message)
            }

            try await assertStartsAChild("own window", in: agent.window)

            // This window loaded the agent's workspace before the agent's tab had a session. It gets no workspace of its
            // own, because the agent's window would then reload its list without the unsaved one.
            let other = try await makeWindow()
            var workspace = try XCTUnwrap(agent.window.workspaceManager.activeWorkspace)
            for index in workspace.composeTabs.indices {
                workspace.composeTabs[index].activeAgentSessionID = nil
            }
            other.workspaceManager.workspaces.append(workspace)
            try other.mcpServer.bindTabForConnection(
                connectionID: run.connectionID,
                clientName: nil,
                tabID: agent.tabID,
                workspaceID: workspace.id,
                windowID: other.windowID,
                runID: run.runID,
                explicitlyBound: false
            )
            try await MCPWindowTestSupport.activateWorkspaceForAgentStart(workspace, in: other, reason: "agent-start")
            try await assertStartsAChild("second window", in: other)
        }

        /// Makes a connection that belongs to a run of the agent in the fixture's tab.
        private func seedRun(in fixture: Fixture) async -> (connectionID: UUID, runID: UUID) {
            let manager = ServerNetworkManager.shared
            let connectionID = UUID()
            let runID = UUID()
            await manager.debugSeedRunPolicyState(
                runID: runID,
                windowID: fixture.window.windowID,
                workspaceID: fixture.window.workspaceManager.activeWorkspaceID,
                tabID: fixture.tabID,
                restrictedTools: [],
                additionalTools: nil,
                purpose: .agentModeRun
            )
            await manager.debugSeedConnectionRunRouting(
                connectionID: connectionID, runID: runID, purpose: .agentModeRun, windowID: fixture.window.windowID
            )
            addTeardownBlock {
                await manager.cleanupRunRoutingState(for: runID)
                await manager.debugRemoveConnection(connectionID)
            }
            return (connectionID, runID)
        }

        private func tabsAndSessions(in window: WindowState) -> [[UUID?]] {
            window.workspaceManager.workspaces.flatMap(\.composeTabs).map {
                [$0.id, $0.activeAgentSessionID, window.agentModeViewModel.sessions[$0.id]?.tabID]
            }
        }

        private func close(_ fixture: Fixture) {
            for index in fixture.window.workspaceManager.workspaces.indices {
                fixture.window.workspaceManager.workspaces[index].composeTabs.removeAll { $0.id == fixture.tabID }
            }
        }

        /// Binds a new connection to the fixture's tab. The connection keeps its own copy of the tab,
        /// and the empty set of subscriptions keeps that copy from following the tab.
        private func bindConnection(to fixture: Fixture) throws -> UUID {
            let server = fixture.window.mcpServer
            let connectionID = UUID()
            try server.bindTabForConnection(
                connectionID: connectionID,
                clientName: nil,
                tabID: fixture.tabID,
                workspaceID: XCTUnwrap(fixture.window.workspaceManager.activeWorkspaceID),
                windowID: fixture.window.windowID
            )
            server.tabContextCancellablesByConnectionID[connectionID] = []
            return connectionID
        }

        private func assertAsksForARetry(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
            guard case let .internalError(text?) = error as? MCPError else {
                return XCTFail("Expected a retryable refusal, got \(error)", file: file, line: line)
            }
            XCTAssertTrue(text.hasPrefix("Retryable launch_source_unavailable: "), text, file: file, line: line)
            XCTAssertTrue(text.contains("Retry agent_run op=start."), text, file: file, line: line)
        }

        private func holdFirstLoad(
            reporting firstLoads: XCTestExpectation,
            until secondWaits: XCTestExpectation
        ) async {
            worktreeLoadCount += 1
            guard worktreeLoadCount == 1 else { return }
            firstLoads.fulfill()
            await fulfillment(of: [secondWaits], timeout: 10)
        }

        /// Sends the start as a call that names only the window, which shows the fixture's tab, or over
        /// a connection that is bound to a tab.
        @discardableResult
        private func start(
            _ message: String,
            in fixture: Fixture,
            _ arguments: [String: Value] = [:],
            connectionID: UUID? = nil,
            purpose: MCPRunPurpose? = nil
        ) async throws -> Value {
            let server = fixture.window.mcpServer
            server.setRequestMetadataOverrideForTesting(.init(
                connectionID: connectionID,
                clientName: "tab-worktree-start",
                windowID: fixture.window.windowID,
                runPurpose: purpose,
                tabContextHint: connectionID != nil ? nil : .init(
                    tabID: fixture.tabID,
                    workspaceID: fixture.window.workspaceManager.activeWorkspaceID,
                    windowID: fixture.window.windowID,
                    isFromWindowRoute: true
                )
            ))
            server.setAgentRunDispatchOverrideForTesting { _, tabID, message, _, agentMode in
                self.dispatchedMessages.append(message)
                self.folders[message] = try agentMode.effectiveWorkspacePath(for: agentMode.session(for: tabID))
                    .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
                return .startedRun
            }
            return try await server.executeAgentRunForTesting(args: [
                "op": .string("start"),
                "message": .string(message),
                "model_id": .string("cursor:grok-4.6"),
                "detach": .bool(true)
            ].merging(arguments) { $1 })
        }

        private func result(
            of message: String,
            in fixture: Fixture,
            _ arguments: [String: Value] = [:],
            connectionID: UUID? = nil
        ) async -> Result<Value, Error> {
            do {
                return try await .success(start(message, in: fixture, arguments, connectionID: connectionID))
            } catch {
                return .failure(error)
            }
        }

        private func refusal(
            of message: String,
            in fixture: Fixture,
            _ arguments: [String: Value] = [:],
            connectionID: UUID? = nil
        ) async throws -> MCPError {
            guard case let .failure(error) = await result(of: message, in: fixture, arguments, connectionID: connectionID) else {
                throw MCPError.internalError("\(message): the start was accepted")
            }
            XCTAssertNil(folders[message])
            return try XCTUnwrap(error as? MCPError)
        }

        /// The tab's root is the workspace's first, or comes after another repository named `firstRoot`.
        /// It's the top folder of its repository, or that repository's `subfolder`.
        private func makeFixture(
            owner: MissingWorktreeOwner,
            firstRoot: String? = nil,
            subfolder: String? = nil
        ) async throws -> Fixture {
            let repository = try makeRepository("scoped")
            let checkout = try addWorktree("merged", to: repository)
            let root = subfolder.map { repository.appendingPathComponent($0) } ?? repository
            let worktree = subfolder.map { checkout.appendingPathComponent($0) } ?? checkout
            let listed = try await VCSService.shared.listGitWorktrees(at: repository)
            let worktreeID = try XCTUnwrap(listed.first { $0.branch?.hasSuffix("merged") == true }?.worktreeID)
            let binding = AgentSessionWorktreeBinding(
                id: "tab-worktree-binding",
                repositoryID: "tab-worktree-repository",
                repoKey: root.path,
                logicalRootPath: root.path,
                worktreeID: worktreeID,
                worktreeRootPath: worktree.path,
                worktreeName: "merged",
                source: "test"
            )
            let window = try await makeWindow()
            let manager = window.workspaceManager
            let workspace = try manager.createWorkspace(
                name: "Tab worktree \(UUID().uuidString.prefix(8))",
                repoPaths: (firstRoot.map { try [makeRepository($0).path] } ?? []) + [root.path],
                ephemeral: true
            )
            try await MCPWindowTestSupport.activateWorkspaceForAgentStart(workspace, in: window, reason: "tab-worktree-start")

            let tabID: UUID
            switch owner {
            case .agentSession:
                tabID = try XCTUnwrap(manager.activeWorkspace?.activeComposeTabID)
                let session = await window.agentModeViewModel.ensureSessionReady(tabID: tabID)
                XCTAssertNotNil(window.agentModeViewModel.test_installPersistentSessionBinding(
                    sessionID: UUID(),
                    on: session,
                    compareAndSetInWorkspaceID: workspace.id
                ))
                session.worktreeBindings = [binding]
            case .tab:
                tabID = UUID()
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspace.id })
                manager.workspaces[index].composeTabs.append(
                    ComposeTabState(id: tabID, name: "Scoped", worktreeScope: .bound([binding]))
                )
            }
            return Fixture(window: window, tabID: tabID, root: root, worktree: worktree, binding: binding)
        }

        private func makeWindow() async throws -> WindowState {
            let window = MCPWindowTestSupport.makeWindowWithoutAutoStart()
            WindowStatesManager.shared.registerWindowState(window)
            addTeardownBlock { @MainActor in
                window.beginClose()
                await window.workspaceFilesViewModel.unloadAllRootFolders()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            try await MCPWindowTestSupport.waitForInitialization(of: window)
            window.agentModeViewModel.setAgentModeActive(true)
            window.apiSettingsViewModel.isCursorConnected = true
            return window
        }

        private func makeRepository(_ name: String) throws -> URL {
            let repository = try ReviewGitRepositoryFixture()
            repositories.append(repository)
            return try repository.makeRepository(named: name, files: ["README.md": name, "Sources/Main.swift": name]).resolvingSymlinksInPath()
        }

        private func addWorktree(_ branch: String, to root: URL) throws -> URL {
            let worktree = root.deletingLastPathComponent().appendingPathComponent("\(branch)-worktree", isDirectory: true)
            _ = try XCTUnwrap(repositories.last).runGit(["worktree", "add", "-b", branch, worktree.path, "HEAD"], at: root)
            return worktree
        }
    }
#endif
