import Foundation
import MCP
import RepoPromptDomainRuntime
@testable import RepoPromptMCP
import RepoPromptShared
import XCTest

final class DirectHeadlessCompositionTests: XCTestCase {
    func testCanonicalDefinitionsMatchReadableGeneratedReviewSnapshot() throws {
        let root = try RepoRoot.url()
        let snapshotURL = root.appendingPathComponent("docs/spec/mcp-domain-canonical-tool-definitions.generated.json")
        let updateMarker = root.appendingPathComponent(".build/update-mcp-domain-schema-review-snapshot")
        let generated = try MCPDomainCanonicalToolDefinitions.reviewSnapshotData()
        if FileManager.default.fileExists(atPath: updateMarker.path) {
            try generated.write(to: snapshotURL, options: .atomic)
            try FileManager.default.removeItem(at: updateMarker)
        }
        XCTAssertEqual(try Data(contentsOf: snapshotURL), generated)
    }

    private func withHeadlessRuntime(
        _ body: (MCPDomainRuntime, DomainStandaloneScopeID, DirectHeadlessDomainContext, DomainDirectSettingsStore) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-headless-bind-window-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = MCPDomainRuntime(configuration: DomainRuntimeConfiguration(
            mode: .standalone,
            profileIdentifier: "test",
            storageDirectory: root.appendingPathComponent("Runtime", isDirectory: true),
            eventDirectory: root.appendingPathComponent("Events", isDirectory: true),
            temporaryDirectory: root.appendingPathComponent("Temporary", isDirectory: true)
        ))
        try await runtime.start()
        let scopeID = DomainStandaloneScopeID()
        _ = try await runtime.standaloneScopeCoordinator.register(
            scopeID: scopeID,
            connectionID: UUID(),
            workingDirectories: []
        )
        let context = DirectHeadlessDomainContext(runtime: runtime, scopeID: scopeID)
        let settingsStore = DomainDirectSettingsStore(
            persistence: runtime.persistenceCoordinator,
            profileIdentifier: runtime.configuration.profileIdentifier
        )
        do {
            try await body(runtime, scopeID, context, settingsStore)
        } catch {
            _ = await runtime.shutdown()
            throw error
        }
        _ = await runtime.shutdown()
    }

    /// Installs every headless tool, as the server does.
    private func installTools(
        runtime: MCPDomainRuntime, scopeID: DomainStandaloneScopeID,
        context: DirectHeadlessDomainContext, settingsStore: DomainDirectSettingsStore
    ) async throws -> (global: DirectHeadlessGlobalBackend, installation: MCPDomainStandaloneToolInstallation) {
        let global = DirectHeadlessGlobalBackend(
            runtime: runtime,
            scopeID: scopeID,
            context: context,
            settingsStore: settingsStore
        )
        let providers = DirectHeadlessProviderCoordinator(
            runtime: runtime,
            context: context,
            settingsStore: settingsStore,
            environment: [:]
        )
        let installation = try await MCPDomainStandaloneToolInstaller.install(
            runtime: runtime,
            scopeID: scopeID,
            backends: MCPDomainStandaloneCapabilityBackends(
                global: global,
                workspace: DirectHeadlessWorkspaceBackend(context: context),
                filesystem: DirectHeadlessFilesystemBackend(context: context),
                conversation: DirectHeadlessConversationBackend(coordinator: providers),
                versionControl: DirectHeadlessVersionControlBackend(runtime: runtime, context: context),
                agent: DirectHeadlessAgentBackend(coordinator: providers),
                history: DirectHeadlessHistoryBackend(runtime: runtime)
            )
        )
        return (global, installation)
    }

    /// A verified client that may change only what `granted` names, such as `manage_selection.set`, inside `roots`.
    private func client(
        of runtime: MCPDomainRuntime, connectionID: UUID, generation: UInt64, granted: Set<String>, roots: Set<String> = []
    ) -> DomainToolInvocationSecurityContext {
        DomainToolInvocationSecurityContext(
            principal: DomainClientPrincipal(
                principalID: UUID(), stableKey: "client:test", displayName: "test client", kind: .runScoped,
                assurance: .verifiedProcess, processID: 42, runID: UUID(), provider: "test",
                verifiedIdentityFingerprint: "client:test"
            ),
            connectionID: connectionID, connectionGeneration: generation, invocationID: UUID(),
            runtimeID: runtime.identity.runtimeID, runtimeGeneration: runtime.identity.lifecycleGeneration,
            authorizedCanonicalRoots: roots, routing: .resolved,
            ephemeralGrantedToolNames: [], ephemeralGrantedOperations: granted
        )
    }

    private func request(_ arguments: [String: Value]) throws -> DomainPhysicalToolRequest {
        try DomainPhysicalToolRequest(argumentsJSON: JSONEncoder().encode(arguments), securityContext: nil)
    }

    private func callInstalledTool(
        _ tool: String, _ arguments: [String: Value], runtime: MCPDomainRuntime, scopeID: DomainStandaloneScopeID,
        as caller: DomainToolInvocationSecurityContext
    ) async throws -> Value {
        let resolution = await runtime.toolRegistry.resolve(
            toolName: tool,
            scope: MCPGlobalToolName.orderedToolNames.contains(tool) ? .application : .standalone(id: scopeID)
        )
        let binding = try XCTUnwrap(resolution, tool).binding
        return try await MCPDomainInvocationSecurityContext.$current.withValue(caller) {
            try await binding(arguments)
        }
    }

    /// Gives `body` a function that calls an installed tool. The client is bound to a workspace whose only folder
    /// isn't a Git repository, and may change things inside that folder, as the server's client may.
    private func withInstalledTools(
        granted: Set<String> = [],
        _ body: (_ folder: URL, _ call: (String, [String: Value]) async throws -> Value) async throws -> Void
    ) async throws {
        try await withHeadlessRuntime { runtime, scopeID, context, settingsStore in
            let (global, installation) = try await installTools(
                runtime: runtime, scopeID: scopeID, context: context, settingsStore: settingsStore
            )
            let folder = runtime.configuration.temporaryDirectory.appendingPathComponent("Folder", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let workspace: [String: Value] = [
                "action": "create", "name": "Test", "folder_path": .string(folder.path), "switch_to_created": true
            ]
            _ = try await global.manageWorkspaceLifecycle(DomainPhysicalToolRequest(
                argumentsJSON: JSONEncoder().encode(workspace), securityContext: nil
            ))
            let connection = try await runtime.standaloneScopeCoordinator.snapshot(scopeID: scopeID).registration
            let boundFolder = folder.standardizedFileURL.resolvingSymlinksInPath()
            try await body(boundFolder) { tool, arguments in
                let caller = client(
                    of: runtime, connectionID: connection.connectionID, generation: connection.generation,
                    granted: granted, roots: [boundFolder.path]
                )
                return try await callInstalledTool(tool, arguments, runtime: runtime, scopeID: scopeID, as: caller)
            }
            await MCPDomainStandaloneToolInstaller.uninstall(installation, runtime: runtime)
        }
    }

    /// Calls the installed tools and checks that each reply or error contains its `text`.
    private func checkInstalledCalls(
        replies: [(tool: String, arguments: [String: Value], text: String)],
        refusals: [(tool: String, arguments: [String: Value], text: String)]
    ) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try await withInstalledTools { _, call in
            for (tool, arguments, text) in replies {
                do {
                    let reply = try await String(decoding: encoder.encode(call(tool, arguments)), as: UTF8.self)
                    XCTAssertTrue(reply.contains(text), "\(tool) \(arguments) replied: \(reply)")
                } catch {
                    XCTFail("\(tool) \(arguments) was refused: \(error.localizedDescription)")
                }
            }
            for (tool, arguments, text) in refusals {
                do {
                    let reply = try await call(tool, arguments)
                    XCTFail("\(tool) \(arguments) wasn't refused: \(reply)")
                } catch {
                    let message = error.localizedDescription
                    XCTAssertTrue(message.contains(text), "\(tool) \(arguments) was refused with: \(message)")
                }
            }
        }
    }

    /// A selection takes effect although the client writes the operation in mixed case, and the path keeps its case.
    func testHeadlessSelectsAPathWhateverTheCaseOfTheOperation() async throws {
        try await withInstalledTools(granted: ["manage_selection.set"]) { folder, call in
            let path = Value.string(folder.appendingPathComponent("MixedCase.swift").path)
            _ = try await call("manage_selection", ["op": "SeT", "paths": [path]])
            let reply = try await call("manage_selection", ["op": "GeT"])
            XCTAssertEqual(reply.objectValue?["selection"], [path])
        }
    }

    /// The app ignores the case of an operation except for `history`, and runs a default or refuses the call if it is
    /// missing.
    func testHeadlessToolsReadTheOperationAsTheAppDoes() async throws {
        try await checkInstalledCalls(replies: [
            ("bind_context", ["op": " StAtUs "], #""binding":{"#),
            ("oracle_utils", ["op": "Models"], #""op":"models""#),
            ("git", [:], #""op":"status""#),
            ("agent_manage", [:], #""sessions":[]"#),
            ("manage_selection", [:], #""operation":"get""#),
            ("prompt", [:], #"{"prompt":""}"#),
            ("workspace_context", [:], #""selection":[]"#)
        ], refusals: [
            ("history", ["op": "List_Sessions"], "Use list_sessions, search, time, or get_session"),
            ("agent_run", [:], "session_id must be a UUID"),
            ("app_settings", [:], "app_settings requires a string 'op'"),
            ("bind_context", [:], "bind_context requires a string 'op'"),
            ("manage_workspaces", [:], "manage_workspaces requires a string 'action'"),
            ("manage_worktree", [:], "manage_worktree requires a string 'op'"),
            ("oracle_utils", [:], "oracle_utils requires a string 'op'"),
            ("history", ["op": .null], "history requires a string 'op'"),
            ("file_actions", [:], "file_actions requires a string 'action'"),
            ("agent_explore", [:], "agent_explore requires a string 'op'")
        ])
    }

    /// Without a Git repository, headless still refuses what it can't do, and accepts a plain diff.
    func testHeadlessRefusesWhatItCannotDo() async throws {
        let onlyInTheApp = "artifacts=true or scope=selected is unavailable with --backend headless"
        try await checkInstalledCalls(replies: [
            ("git", ["op": "diff", "artifacts": false, "scope": "all"], #"{"op":"diff","repositories":[]}"#)
        ], refusals: [
            ("oracle_utils", ["op": "sessions"], "oracle_utils op 'sessions' is unavailable with --backend headless"),
            ("oracle_utils", ["op": "bogus"], "oracle_utils op 'bogus' is unavailable with --backend headless"),
            ("git", ["op": "bogus"], "unknown git op: bogus"),
            ("git", ["op": "DiFf", "artifacts": true], onlyInTheApp),
            ("git", ["op": "diff", "scope": " Selected "], onlyInTheApp)
        ])
    }

    /// A handler gets the word that the client sent, in the tool's spelling, and never what the diagnostics make of it,
    /// such as `move` for `rename`. The other arguments stay as they are.
    func testHeadlessChangesOnlyTheSpellingOfTheOperation() throws {
        let calls: [(tool: String, key: String, sent: String, read: String)] = [
            ("file_actions", "action", "Rename", "rename"),
            ("agent_manage", "op", " Handoff ", "handoff"),
            ("app_settings", "op", "Bogus", "bogus"),
            ("manage_selection", "op", " Add ", " add "),
            ("prompt", "op", " SET ", "set")
        ]
        for (tool, key, sent, read) in calls {
            let arguments = try MCPDomainStandaloneToolInstaller.operationArguments(
                toolName: tool, arguments: [key: .string(sent), "text": " Keep Me "]
            )
            XCTAssertEqual(arguments, [key: .string(read), "text": " Keep Me "], tool)
        }
    }

    /// The server checks the operation of the agent tools itself, before it calls the installed tool.
    func testHeadlessChecksAgentOperationsBeforeDispatch() throws {
        XCTAssertEqual(try DirectHeadlessMCPService.validatedCallArguments(toolName: "agent_run", arguments: [:]), ["op": "wait"])
        for tool in ["agent_run", "agent_explore"] {
            let arguments = try DirectHeadlessMCPService.validatedCallArguments(
                toolName: tool, arguments: ["op": " Start ", "message": " Keep Me "]
            )
            XCTAssertEqual(arguments, ["op": "start", "message": " Keep Me "], tool)
            XCTAssertThrowsError(try DirectHeadlessMCPService.validatedCallArguments(
                toolName: tool, arguments: ["op": "Steer"]
            )) { error in
                XCTAssertTrue(error.localizedDescription.contains("\(tool) requires a supported string op"), "\(error)")
            }
        }
    }

    func testHeadlessRejectsAdditionalOraclesBeforeCheckingProviderInputs() async throws {
        try await withHeadlessRuntime { runtime, _, context, store in
            let backend = DirectHeadlessConversationBackend(coordinator: DirectHeadlessProviderCoordinator(
                runtime: runtime, context: context, settingsStore: store, environment: [:]
            ))
            for value in [Value.array([]), .null, .string("model"), .array([.string("model")])] {
                let request = try DomainPhysicalToolRequest(
                    argumentsJSON: JSONEncoder().encode(["additional_oracles": value]), securityContext: nil
                )
                for call in [backend.startOracleConversation, backend.continueOracleConversation, backend.buildContext] {
                    do {
                        _ = try await call(request)
                        XCTFail("Accepted additional_oracles: \(value)")
                    } catch {
                        let expected = value.isNull ? "requires" : "additional_oracles"
                        XCTAssertTrue(error.localizedDescription.contains(expected), "\(error)")
                    }
                }
            }
        }
    }

    /// The permission check and the tool agree on the kind of an `apply_edits` request, also when a client wraps the
    /// arguments, or sends a value that is null or has the wrong type.
    func testHeadlessChecksThePermissionForTheEditThatTheToolMakes() throws {
        let edit: [String: Value] = ["search": .string("a"), "replace": .string("b")]
        let single = ApplyEditsMode.single(search: "a", replace: "b", replaceAll: false)
        let cases: [(arguments: [String: Value], mode: ApplyEditsMode, action: String)] = [
            (["rewrite": .string("[]"), "on_missing": .string("create")], .rewrite(newText: "[]", onMissing: .create), "rewrite"),
            (edit.merging(["rewrite": .null]) { $1 }, single, "replace"),
            (edit.merging(["edits": .null]) { $1 }, single, "replace"),
            (
                ["rewrite": .int(5), "edits": .array([.object(edit)])],
                .batch([ApplyEditsOperation(search: "a", replace: "b", replaceAll: false)]),
                "batch"
            )
        ]
        for testCase in cases {
            let plain = testCase.arguments.merging(["path": .string("New.swift")]) { $1 }
            for sent in [plain, ["args": .object(plain)], ["apply_edits": .object(plain)]] {
                let arguments = try DirectHeadlessMCPService.validatedCallArguments(toolName: "apply_edits", arguments: sent)
                let operation = MCPDomainProtectedMutationToolProvider.operation(toolName: "apply_edits", arguments: arguments)
                XCTAssertEqual(operation?.action, testCase.action, "\(sent)")
                let request = try ApplyEditsRequestBuilder().buildFromNormalizedPayload(arguments)
                XCTAssertEqual(request.mode, testCase.mode, "\(sent)")
            }
        }
    }

    /// A wrapped rewrite needs the permission for a rewrite.
    func testHeadlessRefusesAWrappedRewriteWithoutItsPermission() async throws {
        try await withHeadlessRuntime { runtime, _, context, _ in
            let backend = DirectHeadlessFilesystemBackend(context: context)
            let applyEdits = try runtime.protectedMutationProvider.protectedBinding(MCPDomainToolBinding(
                definition: XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.applyEdits)),
                operation: { arguments in
                    let request = try DomainPhysicalToolRequest(argumentsJSON: JSONEncoder().encode(arguments), securityContext: nil)
                    _ = try await backend.applyFileEdits(request)
                    return .string("edited")
                }
            ))
            let arguments = try DirectHeadlessMCPService.validatedCallArguments(
                toolName: MCPWindowToolName.applyEdits,
                arguments: ["args": .object(["path": .string("New.swift"), "rewrite": .string("text")])]
            )
            for (granted, isRefused) in [("apply_edits.replace", true), ("apply_edits.rewrite", false)] {
                let caller = client(of: runtime, connectionID: UUID(), generation: 1, granted: [granted])
                do {
                    _ = try await MCPDomainInvocationSecurityContext.$current.withValue(caller) { try await applyEdits(arguments) }
                    XCTFail("The fixture has no workspace for the edit")
                } catch DomainMutationPolicyError.grantMissing {
                    XCTAssertTrue(isRefused, granted)
                } catch DirectHeadlessDomainContext.Error.routingUnavailable {
                    XCTAssertFalse(isRefused, granted)
                }
            }
        }
    }

    /// The client that started the server edits the bound workspace without a grant. An edit outside its folders stays
    /// refused, and so do the four workspace operations and creating a worktree, even inside them.
    func testTheServersClientEditsTheBoundWorkspaceWithoutAGrant() async throws {
        try await withInstalledTools(granted: DirectHeadlessMCPService.topLevelDefaultMutationOperations) { folder, call in
            let inside = folder.appendingPathComponent("Inside.txt")
            _ = try await call("apply_edits", ["path": .string(inside.path), "rewrite": "inside", "on_missing": "create"])
            XCTAssertEqual(try String(contentsOf: inside, encoding: .utf8), "inside")

            let outside = folder.deletingLastPathComponent().appendingPathComponent("Outside.txt")
            do {
                let reply = try await call("apply_edits", ["path": .string(outside.path), "rewrite": "outside", "on_missing": "create"])
                XCTFail("An edit outside the workspace wasn't refused: \(reply)")
            } catch DirectHeadlessDomainContext.Error.pathOutsideWorkspace {
                XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
            }
            let new = Value.string(folder.appendingPathComponent("New").path)
            let needingAGrant: [(tool: String, arguments: [String: Value])] = [
                ("manage_workspaces", ["action": "create", "name": "New", "folder_path": new]),
                ("manage_workspaces", ["action": "delete", "workspace": "Test"]),
                ("manage_workspaces", ["action": "add_folder", "folder_path": new]),
                ("manage_workspaces", ["action": "remove_folder", "folder_path": .string(folder.path)]),
                ("manage_worktree", ["op": "create", "path": new])
            ]
            for (tool, arguments) in needingAGrant {
                do {
                    let reply = try await call(tool, arguments)
                    XCTFail("\(tool) \(arguments) wasn't refused: \(reply)")
                } catch {
                    XCTAssertEqual(error as? DomainMutationPolicyError, .grantMissing, "\(tool) \(arguments)")
                }
            }
        }
    }

    /// A server that starts without a workspace refuses an edit and a workspace change that names no workspace, binds
    /// itself with `bind_context`, and binds again with `manage_workspaces` after its workspace is deleted. A bind
    /// while the bound workspace's folder is missing stays refused. Each call gets the context that the server builds
    /// before it.
    func testAServerWithoutAWorkspaceBindsItself() async throws {
        try await withHeadlessRuntime { runtime, scopeID, context, settingsStore in
            let (global, installation) = try await installTools(
                runtime: runtime, scopeID: scopeID, context: context, settingsStore: settingsStore
            )
            var folders: [URL] = []
            var tabs: [DomainContextIdentity] = []
            for name in ["First", "Second", "Third"] {
                let folder = runtime.configuration.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let created = try await global.manageWorkspaceLifecycle(request([
                    "action": "create", "name": .string(name), "folder_path": .string(folder.path)
                ]))
                let reply = try JSONDecoder().decode(Value.self, from: created.json).objectValue
                try tabs.append(DomainContextIdentity(
                    workspaceID: XCTUnwrap(reply?["workspace_id"]?.stringValue.flatMap(UUID.init(uuidString:))),
                    contextID: XCTUnwrap(reply?["context_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                ))
                folders.append(folder)
            }
            let registration = try await runtime.standaloneScopeCoordinator.snapshot(scopeID: scopeID).registration
            let connection = DirectHeadlessMCPService.ConnectionContext(
                connectionID: registration.connectionID,
                connectionGeneration: registration.generation,
                principal: DomainClientPrincipal(
                    principalID: UUID(), stableKey: "client:test", displayName: "test client", kind: .runScoped,
                    assurance: .verifiedProcess, processID: 42, runID: scopeID.rawValue, provider: "test",
                    verifiedIdentityFingerprint: "client:test"
                ),
                policyProfile: .direct,
                restrictedToolNames: [],
                additionalToolNames: [],
                ephemeralGrantedOperations: DirectHeadlessMCPService.topLevelDefaultMutationOperations
            )
            func call(_ tool: String, _ arguments: [String: Value]) async throws -> Value {
                let security = await DirectHeadlessMCPService.securityContext(
                    domainContext: context, connection: connection, invocationID: UUID()
                )
                return try await callInstalledTool(tool, arguments, runtime: runtime, scopeID: scopeID, as: security)
            }
            func binding() async throws -> DomainBinding {
                try await runtime.standaloneScopeCoordinator.snapshot(scopeID: scopeID).binding
            }
            func assertRefused<Failure: Error & Equatable>(
                _ tool: String, _ arguments: [String: Value], with expected: Failure,
                file: StaticString = #filePath, line: UInt = #line
            ) async {
                do {
                    let reply = try await call(tool, arguments)
                    XCTFail("\(tool) \(arguments) wasn't refused: \(reply)", file: file, line: line)
                } catch {
                    XCTAssertEqual(error as? Failure, expected, "\(tool) \(arguments)", file: file, line: line)
                }
            }

            let newFile = folders[0].appendingPathComponent("New.txt")
            await assertRefused(
                "apply_edits", ["path": .string(newFile.path), "rewrite": "text", "on_missing": "create"],
                with: DomainMutationPolicyError.connectionUnbound
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: newFile.path))
            await assertRefused(
                "manage_workspaces", ["action": "hide"], with: DomainReadContextResolutionError.unboundConnection
            )

            _ = try await call("bind_context", ["op": "bind", "context_id": .string(tabs[0].contextID.uuidString)])
            let first = try await binding()
            XCTAssertTrue(first.ordinaryContextMatches(tabs[0]), "\(first)")

            _ = try await global.manageWorkspaceLifecycle(request([
                "action": "delete", "workspace": .string(tabs[0].workspaceID.uuidString)
            ]))
            let afterDeletion = try await binding()
            XCTAssertEqual(afterDeletion, .unbound)
            _ = try await call("manage_workspaces", ["action": "switch", "workspace": .string(tabs[1].workspaceID.uuidString)])
            let second = try await binding()
            XCTAssertTrue(second.ordinaryContextMatches(tabs[1]), "\(second)")

            try FileManager.default.removeItem(at: folders[1])
            await assertRefused(
                "bind_context", ["op": "bind", "context_id": .string(tabs[2].contextID.uuidString)],
                with: DomainMutationPolicyError.routingContextUnavailable
            )
            let unchanged = try await binding()
            XCTAssertTrue(unchanged.ordinaryContextMatches(tabs[1]), "\(unchanged)")
            await MCPDomainStandaloneToolInstaller.uninstall(installation, runtime: runtime)
        }
    }

    /// Each switch opens its own workspace action, approving everything opens the four actions, and a trusted client
    /// opens none. An action without a switch stays closed.
    func testEachSwitchOpensOnlyItsWorkspaceOperation() {
        let switches: [(action: String, operation: WorkspaceApprovalOperation)] = [
            ("create", .createWorkspace), ("delete", .deleteWorkspace),
            ("add_folder", .addFolder), ("remove_folder", .removeFolder)
        ]
        let trusted = WorkspaceApprovalClientPolicy(
            clientID: "test client", allowedOperations: Set(WorkspaceApprovalOperation.allCases)
        )
        var cases: [(settings: WorkspaceApprovalSettings, opened: [String])] = switches.map {
            (WorkspaceApprovalSettings(autoApproveOperations: [$0.operation]), [$0.action])
        }
        cases.append((WorkspaceApprovalSettings(autoApproveAll: true), switches.map(\.action)))
        cases.append((WorkspaceApprovalSettings(clientPolicies: ["test client": trusted]), []))
        for (settings, opened) in cases {
            let open = (switches.map(\.action) + ["hide"]).filter {
                DirectHeadlessMCPService.approvesWorkspaceAction($0, settings: settings)
            }
            XCTAssertEqual(open, opened, "\(settings)")
        }
    }

    /// A refusal without a grant says what opens a workspace operation or the creation of a worktree. On an unbound
    /// connection, a workspace operation's refusal names its switch but no grant command, and a tool that finds no bound
    /// workspace gives the same message. Any other refusal shows only its message.
    func testARefusalSaysWhatOpensTheOperation() {
        func refusal(
            _ error: any Error, _ tool: String, _ arguments: [String: Value],
            fingerprint: String? = "0a1b2c", sharesAppProfile: Bool = true
        ) -> String {
            DirectHeadlessMCPService.refusalText(
                for: error,
                operation: MCPDomainProtectedMutationToolProvider.operation(toolName: tool, arguments: arguments),
                fingerprint: fingerprint,
                sharesAppProfile: sharesAppProfile
            )
        }
        let command = "\(MCPFilesystemConstants.identity.pathCLICommandName) policy grant --principal-fingerprint 0a1b2c --operation"

        let folder = refusal(DomainMutationPolicyError.grantMissing, "manage_workspaces", ["action": "add_folder"])
        for text in [
            "no active grant covers this operation",
            #"turn on "Add Folder" or "Auto-approve All Operations" under Settings > Workspace Approvals"#,
            "run \(command) manage_workspaces.add_folder in a terminal with a --root for every folder of the bound workspace, plus any folder being added."
        ] {
            XCTAssertTrue(folder.contains(text), folder)
        }

        let worktree = refusal(DomainMutationPolicyError.grantExpired, "manage_worktree", ["op": "create"])
        for text in [
            "The headless server creates a worktree only inside the bound workspace's folders.",
            "run \(command) manage_worktree.create in a terminal with a --root for each bound workspace folder "
                + "that contains the repository or the new worktree."
        ] {
            XCTAssertTrue(worktree.contains(text), worktree)
        }
        XCTAssertFalse(worktree.contains("Workspace Approvals"), worktree)

        let unbound = DomainMutationPolicyError.connectionUnbound
        let creation = refusal(unbound, "manage_workspaces", ["action": "create"])
        for text in [
            "This call needs a bound workspace, and the connection isn't bound to one.",
            #"To allow this operation before that, turn on "Create Workspace" or "Auto-approve All Operations" under "#
                + "Settings > Workspace Approvals",
            "Once the connection is bound, a stored grant works too."
        ] {
            XCTAssertTrue(creation.contains(text), creation)
        }
        XCTAssertFalse(creation.contains("policy grant"), creation)

        let missing = DomainMutationPolicyError.grantMissing
        let unrouted = DomainMutationPolicyError.routingContextUnavailable
        for (text, error) in [
            (refusal(missing, "manage_workspaces", ["action": "delete"], sharesAppProfile: false), missing),
            (refusal(missing, "manage_workspaces", ["action": "delete"], fingerprint: nil), missing),
            (refusal(missing, "manage_workspaces", ["action": "hide"]), missing),
            (refusal(unrouted, "manage_workspaces", ["action": "delete"]), unrouted),
            (refusal(unbound, "apply_edits", ["path": "New.swift"]), unbound),
            (refusal(unbound, "manage_workspaces", ["action": "create"], sharesAppProfile: false), unbound),
            (refusal(DomainReadContextResolutionError.unboundConnection, "manage_workspaces", ["action": "delete"]), unbound)
        ] {
            XCTAssertEqual(text, error.errorDescription)
        }
    }

    func testHeadlessBindContextRejectsAdvertisedWindowSelectorWithoutChangingScope() async throws {
        try await withHeadlessRuntime(checkWindowSelector)
    }

    private func checkWindowSelector(
        runtime: MCPDomainRuntime, scopeID: DomainStandaloneScopeID,
        context: DirectHeadlessDomainContext, settingsStore: DomainDirectSettingsStore
    ) async throws {
        let (global, installation) = try await installTools(
            runtime: runtime, scopeID: scopeID, context: context, settingsStore: settingsStore
        )
        let resolution = await runtime.toolRegistry.resolve(
            toolName: MCPGlobalToolName.bindContext,
            scope: .application
        )
        let bindContext = try XCTUnwrap(resolution).binding
        XCTAssertEqual(
            bindContext.definition,
            MCPDomainCanonicalToolDefinitions.definition(named: MCPGlobalToolName.bindContext)
        )
        let bindingBefore = try await runtime.standaloneScopeCoordinator.snapshot(scopeID: scopeID).binding
        let workspaceCountBefore = await runtime.workspaceStore.snapshot().workspaces.count

        // The same binding answers without window_id, so each failure below is the selector rejection.
        _ = try await bindContext(["op": .string("list")])
        let windowSelectors: [(op: String, windowID: Value)] = [
            ("list", .int(1)),
            ("status", .int(1)),
            ("list", .null),
            ("list", .string("1"))
        ]
        for selector in windowSelectors {
            do {
                _ = try await bindContext(["op": .string(selector.op), "window_id": selector.windowID])
                XCTFail("headless \(selector.op) accepted window_id \(selector.windowID)")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("window_id is unavailable with --backend headless"),
                    error.localizedDescription
                )
            }
        }

        // bind reaches the backend only after protected-mutation authorization, so call the owning
        // backend directly; the window rejection must precede context_id resolution.
        do {
            _ = try await global.routeContext(DomainPhysicalToolRequest(
                argumentsJSON: JSONEncoder().encode([
                    "op": Value.string("bind"),
                    "window_id": .int(1),
                    "context_id": .string(UUID().uuidString)
                ]),
                securityContext: nil
            ))
            XCTFail("headless bind accepted window_id")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("window_id is unavailable with --backend headless"),
                error.localizedDescription
            )
        }

        let bindingAfter = try await runtime.standaloneScopeCoordinator.snapshot(scopeID: scopeID).binding
        XCTAssertEqual(bindingAfter, bindingBefore)
        let workspaceCountAfter = await runtime.workspaceStore.snapshot().workspaces.count
        XCTAssertEqual(workspaceCountAfter, workspaceCountBefore)
        await MCPDomainStandaloneToolInstaller.uninstall(installation, runtime: runtime)
    }

    /// Headless has no worktree projections, so a saved tab with a worktree scope is refused
    /// before it is bound or read, and `create_tab` refuses a worktree selector or a scoped fork
    /// source before it writes the workspace; each would serve the main checkout. The connection
    /// keeps its previous context, and the scoped tab can still be listed and closed.
    func testWorktreeScopedContextsAreRejectedWithoutScopeChanges() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-headless-scoped-tab-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let repoPath = repo.standardizedFileURL.resolvingSymlinksInPath().path
        let runtime = MCPDomainRuntime(configuration: DomainRuntimeConfiguration(
            mode: .standalone,
            profileIdentifier: "test",
            storageDirectory: root.appendingPathComponent("Runtime", isDirectory: true),
            eventDirectory: root.appendingPathComponent("Events", isDirectory: true),
            temporaryDirectory: root.appendingPathComponent("Temporary", isDirectory: true)
        ))
        try await runtime.start()
        let scopeID = DomainStandaloneScopeID()
        _ = try await runtime.standaloneScopeCoordinator.register(
            scopeID: scopeID,
            connectionID: UUID(),
            workingDirectories: []
        )
        let context = DirectHeadlessDomainContext(runtime: runtime, scopeID: scopeID)
        let global = DirectHeadlessGlobalBackend(runtime: runtime, scopeID: scopeID, context: context)

        let workspaceID = UUID()
        let ordinaryID = UUID()
        let scopedID = UUID()
        let binding = AgentSessionWorktreeBinding(
            id: "headless-scoped-binding",
            repositoryID: "headless-scoped-repo",
            repoKey: repoPath,
            logicalRootPath: repoPath,
            worktreeID: "headless-scoped-worktree",
            worktreeRootPath: root.appendingPathComponent("worktree", isDirectory: true).path,
            source: "manage_workspaces.create_tab"
        )
        let savedScope: [String: Any] = try [
            "state": "bound",
            "bindings": [JSONSerialization.jsonObject(with: JSONEncoder().encode(binding))]
        ]
        let document = try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: [
                "id": workspaceID.uuidString,
                "schemaVersion": 1,
                "name": "Scoped headless",
                "repoPaths": [repoPath],
                "activeComposeTabID": ordinaryID.uuidString,
                "composeTabs": [
                    ["id": ordinaryID.uuidString, "name": "Ordinary", "prompt": "", "selectedPaths": []],
                    [
                        "id": scopedID.uuidString,
                        "name": "Scoped",
                        "prompt": "",
                        "selectedPaths": [],
                        "worktreeScope": savedScope
                    ]
                ]
            ] as [String: Any], options: [.sortedKeys]),
            fileURL: runtime.configuration.workspaceStorageDirectory
                .appendingPathComponent("\(workspaceID.uuidString).json", isDirectory: false)
        )
        let created = await runtime.workspaceStore.execute(DomainWorkspaceCommandEnvelope(
            operationID: UUID(),
            expectedCatalogRevision: runtime.workspaceStore.snapshot().catalogRevision,
            origin: .standalone,
            command: .createWorkspace(document)
        ))
        XCTAssertEqual(created.disposition, .applied)

        func assertScopedRefusal(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
            guard case .worktreeScopedContext = error as? DirectHeadlessDomainContext.Error else {
                return XCTFail("Expected the worktree-scope refusal, got \(error)", file: file, line: line)
            }
        }
        let ordinary = DomainContextIdentity(workspaceID: workspaceID, contextID: ordinaryID)
        let scoped = DomainContextIdentity(workspaceID: workspaceID, contextID: scopedID)
        _ = try await global.routeContext(request(["op": .string("bind"), "context_id": .string(ordinaryID.uuidString)]))
        let bindingBefore = try await runtime.standaloneScopeCoordinator.snapshot(scopeID: scopeID).binding

        do {
            _ = try await global.routeContext(request([
                "op": .string("bind"),
                "context_id": .string(scopedID.uuidString)
            ]))
            XCTFail("headless bound a worktree-scoped tab")
        } catch {
            assertScopedRefusal(error)
        }
        do {
            _ = try await context.snapshot(identity: scoped)
            XCTFail("headless took file authority from a worktree-scoped tab")
        } catch {
            assertScopedRefusal(error)
        }
        func savedDocument() async -> Data? {
            await runtime.workspaceStore.snapshot().workspaces
                .first { $0.document.workspaceID == workspaceID }?.document.documentBytes
        }
        let documentBefore = await savedDocument()
        let refusedCreations: [[String: Value]] = [
            ["worktree": .string("feature")],
            ["worktree": .null],
            ["worktree_id": .string("headless-scoped-worktree")],
            ["worktree_repo_root": .string(repoPath)],
            ["worktree_create": .bool(true)],
            ["mode": .string("fork"), "source_tab": .string(scopedID.uuidString)]
        ]
        for refused in refusedCreations {
            let arguments = refused.merging([
                "action": .string("create_tab"),
                "workspace": .string(workspaceID.uuidString)
            ]) { current, _ in current }
            do {
                _ = try await global.manageWorkspaceLifecycle(request(arguments))
                XCTFail("headless create_tab accepted \(refused)")
            } catch {
                assertScopedRefusal(error)
            }
        }
        let documentAfter = await savedDocument()
        XCTAssertEqual(documentAfter, documentBefore)
        let bindingAfter = try await runtime.standaloneScopeCoordinator.snapshot(scopeID: scopeID).binding
        XCTAssertEqual(bindingAfter, bindingBefore)
        let ordinarySnapshot = try await context.snapshot(identity: ordinary)
        XCTAssertEqual(ordinarySnapshot.roots.map(\.path), [repoPath])

        let listed = try await global.manageWorkspaceLifecycle(request(["action": .string("list")]))
        XCTAssertTrue(String(decoding: listed.json, as: UTF8.self).contains(scopedID.uuidString))
        _ = try await global.manageWorkspaceLifecycle(request([
            "action": .string("close_tab"),
            "workspace": .string(workspaceID.uuidString),
            "tab": .string(scopedID.uuidString)
        ]))
        let remaining = await runtime.workspaceStore.snapshot().workspaces
            .first { $0.document.workspaceID == workspaceID }?
            .contexts.map(\.metadata.identity.contextID)
        XCTAssertEqual(remaining, [ordinaryID])

        _ = await runtime.shutdown()
    }

    func testCanonicalContextBuilderPublishesTheAppWorkflowAndExportPolicy() throws {
        let tool = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "context_builder"))
        let properties = try XCTUnwrap(tool.inputSchema.objectValue?["properties"]?.objectValue)
        let description = try XCTUnwrap(properties["export_response"]?.objectValue?["description"]?.stringValue)
        XCTAssertTrue(tool.description.contains(MCPContextBuilderDescriptions.workflow))
        XCTAssertEqual(description, MCPContextBuilderDescriptions.exportResponse)
        let choice = try XCTUnwrap(properties["additional_oracles"]?.objectValue)
        XCTAssertEqual(choice["maxItems"], .int(4))
        XCTAssertEqual(choice["items"]?.objectValue?["type"], .string("string"))
        XCTAssertTrue(description.hasSuffix("Omit it, and a reply from several Oracles that is too long for one reply is still written to a file. False prevents that."))
    }

    func testCanonicalAgentSchemasAdvertiseCursorModelParameterInputs() throws {
        for toolName in ["agent_run", "agent_manage"] {
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
            let schema = try XCTUnwrap(definition.inputSchema.objectValue)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            let parameters = try XCTUnwrap(properties["model_parameters"]?.objectValue, toolName)
            XCTAssertEqual(parameters["type"], .string("array"))
            let items = try XCTUnwrap(parameters["items"]?.objectValue)
            XCTAssertEqual(items["required"], .array([.string("config_id"), .string("value")]))
            let itemProperties = try XCTUnwrap(items["properties"]?.objectValue)
            XCTAssertEqual(itemProperties["config_id"]?.objectValue?["type"], .string("string"))
            XCTAssertEqual(itemProperties["value"]?.objectValue?["type"], .string("string"))
            XCTAssertTrue(definition.description.contains("model_parameters"), toolName)
        }
    }

    func testHeadlessLaunchRejectsUnsupportedModelParametersBeforeProviderStartup() throws {
        XCTAssertThrowsError(try DirectHeadlessProviderCoordinator.resolvedLaunchMessage(args: [
            "message": .string("Reply OK"),
            "model_parameters": .array([
                .object(["config_id": .string("effort"), "value": .string("low")])
            ])
        ])) { error in
            XCTAssertTrue(error.localizedDescription.contains("app-backed Cursor"))
        }
    }

    func testHeadlessAgentManageSchemaAdvertisesListWorkflows() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "agent_manage"))
        let encoded = try JSONEncoder().encode(definition.inputSchema)
        let schema = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(schema.contains("\"list_workflows\""), schema)
    }

    func testHeadlessWorkflowSelectionAppliesCanonicalPromptAndRejectsInvalidReferences() throws {
        let message = "Implement the bounded change."
        XCTAssertEqual(
            try DirectHeadlessProviderCoordinator.resolvedLaunchMessage(args: ["message": .string(message)]),
            message
        )

        for workflow in RepoPromptBuiltInAgentWorkflow.allCases {
            let expected = workflow.wrapUserText(message)
            XCTAssertEqual(
                try DirectHeadlessProviderCoordinator.resolvedLaunchMessage(args: [
                    "message": .string(message),
                    "workflow_id": .string(workflow.rawValue)
                ]),
                expected
            )
            XCTAssertEqual(
                try DirectHeadlessProviderCoordinator.resolvedLaunchMessage(args: [
                    "message": .string(message),
                    "workflow_id": .string("builtin-\(workflow.rawValue)")
                ]),
                expected
            )
            XCTAssertEqual(
                try DirectHeadlessProviderCoordinator.resolvedLaunchMessage(args: [
                    "message": .string(message),
                    "workflow_name": .string(workflow.metadata.displayName)
                ]),
                expected
            )
        }

        XCTAssertThrowsError(try DirectHeadlessProviderCoordinator.resolvedLaunchMessage(args: [
            "message": .string(message),
            "workflow_id": .string("build"),
            "workflow_name": .string("Plan & Build")
        ])) { error in
            XCTAssertTrue(error.localizedDescription.contains("either workflow_id or workflow_name"))
        }
        XCTAssertThrowsError(try DirectHeadlessProviderCoordinator.resolvedLaunchMessage(args: [
            "message": .string(message),
            "workflow_name": .string("missing-workflow")
        ])) { error in
            XCTAssertTrue(error.localizedDescription.contains("was not found"))
        }
    }

    func testHeadlessCodexExecUsesWorkspaceWriteWithoutRemovedFullAutoFlag() {
        let arguments = DirectHeadlessProviderCoordinator.codexExecArguments(model: nil)

        XCTAssertFalse(arguments.contains("--full-auto"))
        XCTAssertEqual(
            Array(arguments.suffix(5)),
            ["--skip-git-repo-check", "--sandbox", "workspace-write", "--json", "-"]
        )
    }

    func testManageWorktreeFencesAbsoluteSelectorsToBoundWorkspaceRoots() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-headless-worktree-fence-\(UUID().uuidString)", isDirectory: true)
        let outside = root.deletingLastPathComponent()
            .appendingPathComponent("rp-headless-foreign-worktree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let allowed = try DirectHeadlessVersionControlBackend.authorizeWorktreePath(root, roots: [root])
        XCTAssertEqual(allowed.path, root.standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertThrowsError(
            try DirectHeadlessVersionControlBackend.authorizeWorktreePath(outside, roots: [root])
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("outside the bound workspace roots"), error.localizedDescription)
        }
    }

    func testHeadlessMergeMutationRejectsPreviewEndpointMovedOutsideViaSymlink() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-headless-merge-fence-\(UUID().uuidString)", isDirectory: true)
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-headless-merge-outside-\(UUID().uuidString)", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        XCTAssertThrowsError(
            try DirectHeadlessVersionControlBackend.revalidateMergeEndpointPaths(
                sourceRoot: root,
                targetRoot: target,
                roots: [root],
                listedWorktrees: [root, target]
            )
        ) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("outside the bound workspace roots"),
                error.localizedDescription
            )
        }
    }

    func testHeadlessMergeMutationRejectsSameRepositorySameHeadWorktreeSwap() throws {
        let repositoryIdentity = "/tmp/headless-repo/.git"
        let head = String(repeating: "a", count: 40)
        let expectedWorktreeIdentity = "/tmp/headless-repo/.git/worktrees/target"
        let currentWorktreeIdentity = "/tmp/headless-repo/.git/worktrees/other"

        XCTAssertThrowsError(
            try DirectHeadlessVersionControlBackend.validateMergeEndpointIdentity(
                expectedHead: head,
                currentHead: head,
                expectedRepositoryIdentity: repositoryIdentity,
                currentRepositoryIdentity: repositoryIdentity,
                expectedWorktreeIdentity: expectedWorktreeIdentity,
                currentWorktreeIdentity: currentWorktreeIdentity
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("endpoint identity changed"), String(describing: error))
        }
    }

    /// The bound folder isn't a repository, so a call that passes the check gets an empty list.
    func testHeadlessGitShowChecksTheRevisionFirst() async throws {
        let sentence = "Invalid Git revision operand: expected a nonempty revision, not an option or control characters."
        try await checkInstalledCalls(replies: [
            ("git", ["op": "show"], #"{"op":"show","repositories":[]}"#)
        ], refusals: [
            ("git", ["op": "show", "ref": "--stat"], sentence),
            ("git", ["op": "show", "ref": ""], sentence),
            ("git", ["op": "show", "ref": "HEAD\n"], sentence)
        ])
    }

    func testHeadlessGitShowReadsTheRequestedRevision() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "HeadlessGitShow")
        defer { fixture.cleanup() }
        try await withInstalledTools { folder, call in
            try fixture.initializeRepository(at: folder)
            for (contents, message) in [("one\n", "Initial commit"), ("one\ntwo\n", "Second commit")] {
                try fixture.write(contents, to: "README.md", at: folder)
                try fixture.stage("README.md", at: folder)
                try fixture.commit(message, at: folder)
            }
            // With a file of the same name, `HEAD` must still be read as the revision.
            try fixture.write("collision\n", to: "HEAD", at: folder)

            let requests: [(arguments: [String: Value], message: String)] = [
                (["op": "show", "ref": "HEAD"], "Second commit"),
                (["op": "show"], "Second commit"),
                (["op": "show", "ref": "HEAD~1"], "Initial commit")
            ]
            for (arguments, message) in requests {
                let reply = try await String(decoding: JSONEncoder().encode(call("git", arguments)), as: UTF8.self)
                XCTAssertTrue(reply.contains(message), "\(arguments) replied: \(reply)")
            }
        }
    }
}
