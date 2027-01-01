import Combine
import Darwin
import Foundation
import JSONSchema
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptShared
import XCTest

#if DEBUG
    @MainActor
    final class MCPExportWatchdogIntegrationTests: XCTestCase {
        func testPromptSetDoesNotReplaySelectionAfterManageSelectionCompletes() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let gate = MCPExecutionIgnoringCancellationGate()
                let secondRelativePath = "Sources/PostPromptSelection.swift"
                let secondURL = context.rootURL.appendingPathComponent(secondRelativePath)

                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    _ = try await context.window.workspaceFileContextStore.createFile(
                        rootID: context.rootID,
                        relativePath: secondRelativePath,
                        content: SwiftFixtureSource.emptyStruct("PostPromptSelection")
                    )
                    let initialSelection = try await endpoint.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "set", "paths": [context.fileURL.path]]
                    )
                    XCTAssertFalse(initialSelection.rawJSON.contains("\"isError\":true"), initialSelection.rawJSON)

                    manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { tabID in
                        guard tabID == context.tabID, await gate.enteredCount() == 0 else { return }
                        await gate.enterAndWait()
                    }
                    let promptResponse = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "prompt-only-selection-race"]
                    )
                    XCTAssertFalse(promptResponse.rawJSON.contains("\"isError\":true"), promptResponse.rawJSON)

                    let promptReplayEntered = await Self.waitUntil(timeout: .milliseconds(500)) {
                        await gate.enteredCount() == 1
                    }
                    if !promptReplayEntered {
                        await gate.release()
                    }
                    let updatedSelection = try await endpoint.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "set", "paths": [secondURL.path]]
                    )
                    XCTAssertFalse(updatedSelection.rawJSON.contains("\"isError\":true"), updatedSelection.rawJSON)
                    await gate.release()
                    await manager.waitForComposeTabStateApplicationForTesting()

                    let storedSelection = try XCTUnwrap(manager.composeTab(with: context.tabID)?.selection)
                    XCTAssertEqual(Set(storedSelection.selectedPaths), Set([secondURL.path]))
                    let visibleSelection = Set(context.window.workspaceFilesViewModel.selectedFiles.map(\.fullPath))
                    XCTAssertEqual(visibleSelection, Set([secondURL.path]))
                    XCTAssertFalse(promptReplayEntered)

                    manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting(nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await gate.release()
                    manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting(nil)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testPromptSetBumpsWorkspaceStateVersionOnlyWhenTextChanges() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                // The live editor's debounced observers bump the state version on their own
                // timers, so a background tab keeps them out of the measurement.
                let backgroundTabID = UUID()

                do {
                    let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == context.workspaceID })
                    // Loading a tab with automatic codemaps on schedules a delayed codemap sync, which also bumps
                    // the version, so the active tab loads with them off.
                    let activeTabIndex = try XCTUnwrap(
                        manager.workspaces[workspaceIndex].composeTabs.firstIndex { $0.id == context.tabID }
                    )
                    manager.workspaces[workspaceIndex].composeTabs[activeTabIndex].selection = StoredSelection(
                        codemapAutoEnabled: false
                    )
                    manager.workspaces[workspaceIndex].composeTabs.append(
                        ComposeTabState(id: backgroundTabID, name: "Background")
                    )
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    try await Self.bindTab(backgroundTabID, endpoint: endpoint, context: context)
                    XCTAssertNotEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, backgroundTabID)

                    let versionBeforeChange = manager.debugStateVersionForWorkspace(context.workspaceID)
                    let changed = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "background prompt"]
                    )
                    XCTAssertFalse(changed.rawJSON.contains("\"isError\":true"), changed.rawJSON)
                    XCTAssertEqual(manager.composeTab(with: backgroundTabID)?.promptText, "background prompt")
                    let versionAfterChange = manager.debugStateVersionForWorkspace(context.workspaceID)
                    XCTAssertGreaterThan(versionAfterChange, versionBeforeChange)

                    let unchanged = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "background prompt"]
                    )
                    XCTAssertFalse(unchanged.rawJSON.contains("\"isError\":true"), unchanged.rawJSON)
                    XCTAssertEqual(manager.debugStateVersionForWorkspace(context.workspaceID), versionAfterChange)

                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testPromptSetMatchingStoredTextStillReplacesUnstoredEditorEdit() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let editor = context.window.promptManager

                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, context.tabID)
                    let stored = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "stored prompt"]
                    )
                    XCTAssertFalse(stored.rawJSON.contains("\"isError\":true"), stored.rawJSON)
                    // The app stores typed text after a moment. Nothing suspends between this closure, where the
                    // `prompt` tool sets the text, and the write, so the app can't store the edit in between.
                    try await ServerNetworkManager.$currentConnectionID.withValue(endpoint.connectionID) {
                        _ = try await context.window.mcpServer.updateCurrentTabContext(toolName: MCPWindowToolName.prompt) { tab in
                            editor.promptText = "unstored edit"
                            tab.promptText = "stored prompt"
                        }
                    }
                    XCTAssertEqual(manager.composeTab(with: context.tabID)?.promptText, "stored prompt")
                    XCTAssertEqual(editor.promptText, "stored prompt")

                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testPromptAppendKeepsTabStateWrittenWhileItCommits() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let server = context.window.mcpServer
                let editor = context.window.promptManager
                let otherTabID = UUID()
                try Self.appendBackgroundTab(otherTabID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                let before = try await endpoint.callTool(
                    name: MCPWindowToolName.prompt,
                    arguments: ["op": "set", "text": "stored"]
                )
                XCTAssertFalse(before.rawJSON.contains("\"isError\":true"), before.rawJSON)
                let connectionID = endpoint.connectionID
                let writtenGeneration = (server.tabContextByConnectionID[connectionID]?.readFileAutoSelectionGeneration ?? 0) + 1
                // Between resolving the tab and committing, the user types into the active tab's editor and a
                // read's auto-selection advances the connection's generation. Until the append finishes, the
                // typed text is in neither the stored tab nor the connection's copy of it.
                try await Self.withActiveTabPublicationHeld(context, applyingTabID: otherTabID) {
                    server.setBeforeTabContextMutationCommitForTesting { @MainActor in
                        editor.promptText = "typed meanwhile"
                        server.tabContextByConnectionID[connectionID]?.readFileAutoSelectionGeneration = writtenGeneration
                    }
                    defer { server.setBeforeTabContextMutationCommitForTesting(nil) }

                    let appended = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "append", "text": " then appended", "_rawJSON": true]
                    )
                    XCTAssertFalse(appended.rawJSON.contains("\"isError\":true"), appended.rawJSON)
                    XCTAssertTrue(appended.rawJSON.contains("typed meanwhile then appended"), appended.rawJSON)
                    XCTAssertEqual(manager.composeTab(with: context.tabID)?.promptText, "typed meanwhile then appended")
                    XCTAssertEqual(server.tabContextByConnectionID[connectionID]?.promptText, "typed meanwhile then appended")
                    XCTAssertEqual(
                        server.tabContextByConnectionID[connectionID]?.readFileAutoSelectionGeneration,
                        writtenGeneration
                    )
                }
            }
        }

        func testHintedPromptAppendKeepsUnsavedEditorText() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let editor = context.window.promptManager
                do {
                    // No binding: each call reaches the tab through a one-shot context hint, so the
                    // connection holds no snapshot of the tab when the append commits.
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                    XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, context.tabID)
                    let stored = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "stored", "context_id": context.tabID.uuidString]
                    )
                    XCTAssertFalse(stored.rawJSON.contains("\"isError\":true"), stored.rawJSON)
                    // The editor holds text the stored tab doesn't have yet.
                    manager.setSnapshotsSuspended(true, forTabID: context.tabID)
                    editor.promptText = "unsaved"
                    let server = context.window.mcpServer
                    let connectionID = endpoint.connectionID
                    var snapshotPresentAtCommit: Bool?
                    server.setBeforeTabContextMutationCommitForTesting { @MainActor in
                        snapshotPresentAtCommit = server.tabContextByConnectionID[connectionID] != nil
                    }

                    let appended = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: [
                            "op": "append",
                            "text": " then appended",
                            "context_id": context.tabID.uuidString,
                            "_rawJSON": true
                        ]
                    )
                    server.setBeforeTabContextMutationCommitForTesting(nil)
                    XCTAssertEqual(snapshotPresentAtCommit, false)
                    XCTAssertFalse(appended.rawJSON.contains("\"isError\":true"), appended.rawJSON)
                    XCTAssertTrue(appended.rawJSON.contains("unsaved then appended"), appended.rawJSON)
                    XCTAssertEqual(manager.composeTab(with: context.tabID)?.promptText, "unsaved then appended")
                    XCTAssertEqual(editor.promptText, "unsaved then appended")

                    manager.setSnapshotsSuspended(false, forTabID: context.tabID)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    context.window.mcpServer.setBeforeTabContextMutationCommitForTesting(nil)
                    manager.setSnapshotsSuspended(false, forTabID: context.tabID)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testHintedPromptChangeRevokedBeforeCommitDoesNotMirrorIntoABindingMadeWhileItWaited() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let server = context.window.mcpServer
                let manager = context.window.workspaceManager
                let networkManager = fixture.networkManager
                let clock = MCPExportWatchdogManualClock()
                let gate = MCPExecutionIgnoringCancellationGate()
                let operationID = "hinted-prompt-revoked-\(UUID().uuidString)"
                let otherTabID = UUID()
                var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                do {
                    let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == context.workspaceID })
                    manager.workspaces[workspaceIndex].composeTabs.append(
                        ComposeTabState(id: otherTabID, name: "Other", promptText: "other tab text")
                    )
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                    await networkManager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                    // A hinted prompt change on tab A, held before its commit, ignoring cancellation, until its
                    // deadline revokes it and the reply detaches.
                    server.setBeforeTabContextMutationCommitForTesting {
                        await gate.enterAndWait()
                    }
                    let activeResponseTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: [
                                "op": "set",
                                "text": "hinted text",
                                "context_id": context.tabID.uuidString,
                                "operation_id": operationID,
                                "_rawJSON": true
                            ]
                        )
                    }
                    responseTask = activeResponseTask
                    try await gate.waitUntilEntered(count: 1)
                    try await clock.waitForSleeperCount(1)
                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolExecutionDeadline)
                    try await clock.waitForSleeperCount(1)
                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)
                    let response = try await activeResponseTask.value
                    responseTask = nil
                    XCTAssertEqual(try Self.toolResultObject(response)["mutation_state"] as? String, "not_applied")
                    server.setBeforeTabContextMutationCommitForTesting(nil)

                    // While the revoked call still waits, the connection binds the other tab.
                    let bind = try await endpoint.callTool(
                        name: "bind_context",
                        arguments: ["op": "bind", "context_id": otherTabID.uuidString]
                    )
                    let bindText = try Self.toolResultText(bind)
                    XCTAssertFalse(bindText.contains("Error:"), bindText)
                    XCTAssertEqual(server.tabContextByConnectionID[endpoint.connectionID]?.promptText, "other tab text")

                    await gate.release()
                    let settled = await Self.waitForJournalStatus(.cancelledBeforeCommit, operationID: operationID)
                    XCTAssertTrue(settled)

                    let watched = await Self.editActiveTabAndWaitForItsMirrors(
                        manager: manager,
                        editor: context.window.promptManager,
                        tabID: context.tabID,
                        text: "edited in tab A"
                    )
                    XCTAssertTrue(watched)
                    let binding = server.tabContextByConnectionID[endpoint.connectionID]
                    XCTAssertEqual(binding?.tabID, otherTabID)
                    XCTAssertEqual(binding?.promptText, "other tab text")
                    XCTAssertEqual(binding?.tabName, "Other")

                    await networkManager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    responseTask?.cancel()
                    await gate.release()
                    if let responseTask {
                        _ = try? await responseTask.value
                    }
                    server.setBeforeTabContextMutationCommitForTesting(nil)
                    await networkManager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testOracleExportUsesTheRequestedReplyFormatAndNeverDropsAnswers() async throws {
            try await withLeasedFixture { fixture, endpoint in
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                let context = fixture.contextA
                let server = context.window.mcpServer
                let folder = context.rootURL.appendingPathComponent("prompt-exports")
                let first = "Primary" + String(repeating: "x", count: 42000)
                let last = "Additional"
                let group = try OracleGroupResult(groupID: UUID(), oracleResults: [
                    XCTUnwrap(OracleLaneResult(lane: .init(laneIndex: 0, chatID: "a", modelID: "one"), response: first)),
                    OracleLaneResult(lane: .init(laneIndex: 1, chatID: "b", modelID: "two"), error: .init(
                        code: .providerFailed, message: "Stopped", partialResponse: "Unfinished"
                    )),
                    XCTUnwrap(OracleLaneResult(lane: .init(laneIndex: 2, chatID: "c", modelID: "three"), response: last))
                ])
                server.setOracleChatSendOverrideForTesting { _, _, _, _ in OracleGroupMCPCodec.groupFields(group) }
                defer { server.setOracleChatSendOverrideForTesting(nil) }

                @MainActor
                func ask(export: Bool?, raw: Bool) async throws -> String {
                    var args: [String: Any] = ["message": "Ask", "_rawJSON": raw, "new_chat": true]
                    args["export_response"] = export
                    let response = try await endpoint.callTool(name: MCPWindowToolName.oracleSend, arguments: args)
                    return try Self.toolResultText(response)
                }
                let markdown = try await ask(export: nil, raw: false)
                XCTAssertTrue(markdown.contains(first))
                XCTAssertFalse(markdown.contains("responses_exported"))
                let inline = try await ask(export: false, raw: true)
                XCTAssertTrue(inline.contains(first))
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
                for (index, flag) in [nil, true].enumerated() {
                    let short = try await ask(export: flag, raw: true)
                    XCTAssertTrue(short.contains("responses_exported"))
                    XCTAssertFalse(short.contains(first) || short.contains(last) || short.contains("Unfinished"))
                    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(short.utf8)) as? [String: Any])
                    let path = try Self.assertExportReportsWrittenFile(object, promptExportsDirectory: folder.path, contains: first)
                    let contents = try String(contentsOfFile: path, encoding: .utf8)
                    XCTAssertTrue(contents.contains(last) && contents.contains("Unfinished"))
                    XCTAssertTrue(contents.contains("End of Oracle group: 3 lanes above."))
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, index + 1)
                }
                if FileManager.default.fileExists(atPath: folder.path) {
                    try FileManager.default.removeItem(at: folder)
                }
                try Data().write(to: folder)
                for flag in [nil, true] {
                    let failed = try await ask(export: flag, raw: true)
                    XCTAssertTrue(failed.contains(first) && failed.contains(last) && failed.contains("Unfinished"))
                    XCTAssertFalse(failed.contains("responses_exported"))
                }
            }
        }

        func testBackgroundContextBuilderRefreshesBoundCallerPromptAndExport() async throws {
            let builderPrompt = "builder-final-prompt-\(UUID().uuidString)"
            let provider = ContextBuilderRoutedReplyProvider(reply: builderPrompt)
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let backgroundTabID = UUID()
                let exportURL = context.rootURL.appendingPathComponent("background-builder-export.md")
                let receipts = ContextBuilderCommitReceipts()

                try Self.appendBackgroundTab(backgroundTabID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                try await Self.bindTab(backgroundTabID, endpoint: endpoint, context: context)
                XCTAssertNotEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, backgroundTabID)
                let initialPrompt = try await Self.promptGetText(endpoint)
                XCTAssertEqual(initialPrompt, "")
                let selected = try await endpoint.callTool(
                    name: MCPWindowToolName.manageSelection,
                    arguments: ["op": "set", "paths": [context.fileURL.path]]
                )
                XCTAssertFalse(selected.rawJSON.contains("\"isError\":true"), selected.rawJSON)
                Self.prepareSyntheticContextBuilderRun(context, receipts: receipts)

                try await Self.callContextBuilder(endpoint, instructions: "Find the fixture sentinel.")

                // The builder stored its prompt in the background tab without publishing a snapshot.
                XCTAssertEqual(receipts.values.count, 1)
                let receipt = try XCTUnwrap(receipts.values.first)
                XCTAssertEqual(receipt.identity.workspaceID, context.workspaceID)
                XCTAssertEqual(receipt.identity.tabID, backgroundTabID)
                XCTAssertEqual(receipt.tab.promptText, builderPrompt)
                XCTAssertEqual(receipt.tab.selection.selectedPaths, [context.fileURL.path])
                XCTAssertEqual(manager.composeTab(with: backgroundTabID)?.promptText, builderPrompt)

                // The same bound caller reads and exports that prompt, with no rebind after the run.
                let promptAfterRun = try await Self.promptGetText(endpoint)
                XCTAssertEqual(promptAfterRun, builderPrompt)
                let snapshot = try await endpoint.callTool(
                    name: MCPWindowToolName.workspaceContext,
                    arguments: ["include": ["prompt"], "_rawJSON": true]
                )
                XCTAssertEqual(try Self.toolResultObject(snapshot)["prompt"] as? String, builderPrompt)
                let exported = try await endpoint.callTool(
                    name: MCPWindowToolName.prompt,
                    arguments: [
                        "op": "export",
                        "path": exportURL.path,
                        "copy_preset": "plan",
                        "operation_id": "background-builder-export-\(UUID().uuidString)",
                        "_rawJSON": true
                    ]
                )
                XCTAssertFalse(exported.rawJSON.contains("\"isError\":true"), exported.rawJSON)
                let exportedContent = try String(contentsOf: exportURL, encoding: .utf8)
                XCTAssertEqual(Self.userInstructionsBlocks(in: exportedContent), [builderPrompt], exportedContent)
                XCTAssertTrue(exportedContent.contains(context.sentinel), exportedContent)
                XCTAssertNotEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, backgroundTabID)
            }
        }

        func testContextBuilderRejectsInvalidOracleChoicesBeforeDiscovery() async throws {
            let provider = ContextBuilderRoutedReplyProvider(reply: "Discovery ran.")
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                Self.prepareSyntheticContextBuilderRun(fixture.contextA, receipts: ContextBuilderCommitReceipts())
                let settings = GlobalSettingsStore.shared
                let manager = ModelPresetsManager.shared
                let previous = manager.presets
                let enabled = settings.mcpShowModelPresets()
                let disabled = settings.mcpTemporarilyDisablePresets()
                defer {
                    manager.presets = previous
                    settings.setMCPShowModelPresets(enabled, commit: false)
                    settings.setMCPTemporarilyDisablePresets(disabled, commit: false)
                }
                let id = fixture.contextA.workspaceID
                var profile = settings.effectiveAgentModelsProfile(workspaceID: id)
                profile.additionalOracleModelRaws = [AIModel.gpt5.rawValue]
                fixture.contextA.window.apiSettingsViewModel.isOpenAIKeyValid = true
                manager.presets = [ModelPreset(name: "Plan", model: .gpt54)]
                settings.setMCPTemporarilyDisablePresets(false, commit: false)
                let cases: [(mode: String?, ids: [String], usePreset: Bool, enabled: Bool, expected: String)] = [
                    ("plan", ["unknown"], false, true, "Valid IDs (counts): \(AIModel.gpt5.rawValue) (1)"),
                    ("clarify", [], false, true, "additional_oracles requires a response_type"),
                    (nil, [], false, true, "additional_oracles requires a response_type"),
                    ("plan", [AIModel.gpt5.rawValue], true, true, "A Model Preset chooses one Oracle"),
                    ("plan", [AIModel.gpt5.rawValue], false, false, "switched off in Settings")
                ]
                for (mode, ids, usePreset, enabled, expected) in cases {
                    settings.setMCPShowModelPresets(usePreset, commit: false)
                    profile.additionalOraclesEnabled = enabled
                    settings.setWorkspaceAgentModelsProfile(workspaceID: id, profile: profile)
                    var args: [String: Any] = ["instructions": "Check this.", "additional_oracles": ids]
                    args["response_type"] = mode
                    let result = try await endpoint.callTool(name: MCPWindowToolName.contextBuilder, arguments: args)
                    XCTAssertTrue(result.rawJSON.contains("\"isError\":true"), result.rawJSON)
                    XCTAssertTrue(result.rawJSON.contains(expected), result.rawJSON)
                    XCTAssertEqual(provider.userMessages, [])
                    XCTAssertEqual(fixture.contextA.window.mcpServer.tabContextByConnectionID[endpoint.connectionID]?.tabID, fixture.contextA.tabID)
                }
                let clarified = try await endpoint.callTool(name: MCPWindowToolName.contextBuilder, arguments: [
                    "instructions": "Check this.", "response_type": "clarify", "additional_oracles": NSNull()
                ])
                XCTAssertTrue(clarified.rawJSON.contains("Discovery ran."), clarified.rawJSON)
            }
        }

        func testContextBuilderRejectsAChosenGroupIfTheWorkspaceChangesBeforeDiscovery() async throws {
            let provider = ContextBuilderRoutedReplyProvider(reply: "Discovery ran.")
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                let manager = context.window.workspaceManager
                let other = manager.createWorkspace(name: "Other", repoPaths: [context.rootURL.path], ephemeral: true)
                let settings = GlobalSettingsStore.shared
                let presets = settings.mcpShowModelPresets()
                settings.setMCPShowModelPresets(false, commit: false)
                defer { settings.setMCPShowModelPresets(presets, commit: false) }
                Self.prepareSyntheticContextBuilderRun(context, receipts: ContextBuilderCommitReceipts()) {
                    let result = await manager.switchWorkspace(to: other, saveState: false)
                    XCTAssertTrue(result.didSwitch)
                }
                var profile = settings.effectiveAgentModelsProfile(workspaceID: context.workspaceID)
                profile.planningModelRaw = AIModel.gpt54.rawValue
                profile.additionalOracleModelRaws = [AIModel.gpt5.rawValue]
                settings.setWorkspaceAgentModelsProfile(workspaceID: context.workspaceID, profile: profile)
                let result = try await endpoint.callTool(name: MCPWindowToolName.contextBuilder, arguments: [
                    "instructions": "Check this.", "response_type": "plan", "additional_oracles": [AIModel.gpt5.rawValue]
                ])
                XCTAssertEqual(manager.activeWorkspaceID, other.id)
                XCTAssertTrue(result.rawJSON.contains("Only the primary Oracle"), result.rawJSON)
                XCTAssertEqual(provider.userMessages, [])
            }
        }

        func testContextBuilderSendsThePlanOnlyToTheChosenOracles() async throws {
            let prompt = "Check cafe\u{301}.\r\nThen report."
            let provider = ContextBuilderRoutedReplyProvider(reply: prompt)
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                let settings = GlobalSettingsStore.shared
                let presets = settings.mcpShowModelPresets()
                let disabled = settings.mcpTemporarilyDisablePresets()
                let manager = ModelPresetsManager.shared
                let previous = manager.presets
                defer {
                    manager.presets = previous
                    settings.setMCPShowModelPresets(presets, commit: false)
                    settings.setMCPTemporarilyDisablePresets(disabled, commit: false)
                }
                manager.presets = [ModelPreset(name: "Plan", model: .gpt5)]
                settings.setMCPTemporarilyDisablePresets(false, commit: false)
                context.window.apiSettingsViewModel.isOpenAIKeyValid = true
                var sends: [(AIModel, [Data])] = []
                context.window.mcpServer.setOraclePostPackagingTransportOverrideForTesting { message, model in
                    sends.append((model, message.conversationMessages.map { Data($0.content.utf8) }))
                    return (UUID(), Self.completedOracleStream("Done."))
                }
                let cases: [(choice: [AIModel]?, enabled: Bool, asked: [AIModel])] = [
                    ([.gpt54], true, [.gpt61SolHigh, .gpt54]),
                    ([], true, [.gpt61SolHigh]),
                    // Without a choice, the settings are read after the provider check, so the changed primary answers.
                    (nil, false, [.gpt5])
                ]
                for (choice, enabled, asked) in cases {
                    settings.setMCPShowModelPresets(false, commit: false)
                    sends.removeAll()
                    _ = try await endpoint.callTool(name: MCPWindowToolName.manageSelection, arguments: [
                        "op": "set", "paths": [context.fileURL.path]
                    ])
                    Self.prepareSyntheticContextBuilderRun(context, receipts: ContextBuilderCommitReceipts()) {
                        var changed = settings.effectiveAgentModelsProfile(workspaceID: context.workspaceID)
                        changed.planningModelRaw = AIModel.gpt5.rawValue
                        changed.additionalOracleModelRaws = [AIModel.gpt61SolHigh.rawValue]
                        settings.setWorkspaceAgentModelsProfile(workspaceID: context.workspaceID, profile: changed)
                        settings.setMCPShowModelPresets(choice != nil, commit: false)
                    }
                    var profile = settings.effectiveAgentModelsProfile(workspaceID: context.workspaceID)
                    profile.planningModelRaw = AIModel.gpt61SolHigh.rawValue
                    profile.additionalOracleModelRaws = [AIModel.gpt5.rawValue, AIModel.gpt54.rawValue]
                    profile.additionalOraclesEnabled = enabled
                    settings.setWorkspaceAgentModelsProfile(workspaceID: context.workspaceID, profile: profile)
                    var args: [String: Any] = ["instructions": prompt, "response_type": "plan"]
                    args["additional_oracles"] = choice?.map(\.rawValue)
                    let result = try await endpoint.callTool(name: MCPWindowToolName.contextBuilder, arguments: args, timeoutSeconds: 30)
                    XCTAssertFalse(result.rawJSON.contains("\"isError\":true"), result.rawJSON)
                    XCTAssertEqual(sends.map(\.0.rawValue).sorted(), asked.map(\.rawValue).sorted())
                    if asked.count == 1 {
                        XCTAssertEqual(sends.first?.1, [Data("<user_instructions>\n\(prompt)\n</user_instructions>".utf8)])
                    }
                }
            }
        }

        /// An empty selection ends a plan call with a reply instead of an error. The tab still shows it as Context
        /// Builder's unseen failure once the call is over.
        func testAnEmptySelectionIsTheTabsUnseenContextBuilderFailure() async throws {
            let provider = ContextBuilderRoutedReplyProvider(reply: "empty-selection-discovery")
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                let tabID = UUID()
                try Self.appendBackgroundTab(tabID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                try await Self.bindTab(tabID, endpoint: endpoint, context: context)
                context.window.apiSettingsViewModel.isOpenAIKeyValid = true
                let settings = GlobalSettingsStore.shared
                var profile = settings.effectiveAgentModelsProfile(workspaceID: context.workspaceID)
                profile.planningModelRaw = AIModel.gpt5.rawValue
                profile.additionalOracleModelRaws = []
                settings.setWorkspaceAgentModelsProfile(workspaceID: context.workspaceID, profile: profile)
                Self.prepareSyntheticContextBuilderRun(context, receipts: ContextBuilderCommitReceipts())

                let response = try await Self.callContextBuilder(endpoint, instructions: "Plan the change.", responseType: "plan")

                XCTAssertTrue(response.rawJSON.contains("context_builder_discovery_empty"), response.rawJSON)
                let activity = context.window.workspaceManager.tabActivity.activity(
                    for: WorkspaceSelectionIdentity(workspaceID: context.workspaceID, tabID: tabID)
                )
                let failure = try XCTUnwrap(activity?.builderFailure, "The empty selection isn't the tab's failure")
                XCTAssertTrue(failure.message.contains("no files selected"), failure.message)
                XCTAssertTrue(failure.isUnseen)
                XCTAssertNil(activity?.builder, "The call's claim still shows")
            }
        }

        func testContextBuilderSeedsFromCurrentBackgroundPrompt() async throws {
            let staleSeed = "stale-seed-\(UUID().uuidString)"
            let currentSeed = "current-seed-\(UUID().uuidString)"
            let provider = ContextBuilderRoutedReplyProvider(reply: "seed-check-discovery-output")
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let backgroundTabID = UUID()

                try Self.appendBackgroundTab(backgroundTabID, promptText: staleSeed, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                try await Self.bindTab(backgroundTabID, endpoint: endpoint, context: context)
                XCTAssertEqual(
                    context.window.mcpServer.tabContextByConnectionID[endpoint.connectionID]?.promptText,
                    staleSeed
                )
                // A stored-only write, such as a background Context Builder commit, never reaches
                // the caller's binding.
                var tab = try XCTUnwrap(manager.composeTab(with: backgroundTabID))
                tab.promptText = currentSeed
                XCTAssertTrue(manager.updateComposeTabStoredOnly(tab, inWorkspaceID: context.workspaceID))
                Self.prepareSyntheticContextBuilderRun(context, receipts: ContextBuilderCommitReceipts())

                try await Self.callContextBuilder(endpoint, instructions: "Check the run's seed.")

                let messages = provider.userMessages
                XCTAssertEqual(messages.count, 1)
                let message = messages.first ?? ""
                XCTAssertTrue(message.contains(currentSeed), message)
                XCTAssertFalse(message.contains(staleSeed), message)
            }
        }

        func testGitPublishesTheSelectedFileWithSpacesAroundTheScope() async throws {
            let provider = ContextBuilderRoutedReplyProvider(reply: "")
            try await withReviewGitRoots(provider) { fixture, endpoint, roots in
                let context = fixture.contextA
                let tabID = UUID()
                try Self.appendBackgroundTab(tabID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                await Self.seedSelection([roots.fileA], tabID: tabID, context: context)
                try await Self.bindTab(tabID, endpoint: endpoint, context: context)

                let repo = try await roots.descriptors().a
                let response = try await endpoint.callTool(name: MCPWindowToolName.git, arguments: [
                    "op": "diff", "artifacts": true, "scope": " Selected ", "repo_key": repo.repoKey
                ])
                XCTAssertFalse(response.rawJSON.contains("\"isError\":true"), response.rawJSON)

                let manager = context.window.workspaceManager
                let workspace = try XCTUnwrap(manager.workspace(withID: context.workspaceID))
                let directory = manager.workspaceDirectory(for: workspace)
                let store = GitDiffSnapshotStore()
                let id = try XCTUnwrap(store.readCurrentSnapshotID(workspaceDirectory: directory, repoKey: repo.repoKey), response.rawJSON)
                let manifest = try XCTUnwrap(store.readManifest(workspaceDirectory: directory, repoKey: repo.repoKey, snapshotID: id))
                XCTAssertEqual(manifest.scope, .selected)
                XCTAssertEqual(manifest.files.map(\.gitPath), ["A.swift"])
            }
        }

        /// A `context_builder` call from outside Agent Mode freezes the repository of the tab's
        /// starting files as the default for discovery's `git` calls. Repository A is the first
        /// loaded Git root and the starting file is in repository B. The second row calls with a
        /// `context_id` hint, so the snapshot of the Agent session's tab is built fresh and reaches
        /// the freeze with unhydrated worktree bindings.
        func testOutsideReviewFreezesSelectedCheckoutInsteadOfFirstRoot() async throws {
            let rows: [(label: String, inAgentSessionTab: Bool)] = [
                ("bound caller, tab without an Agent session", false),
                ("hinted caller, Agent session tab with unhydrated bindings", true)
            ]
            for row in rows {
                let provider = ContextBuilderRoutedReplyProvider(reply: "outside-review-discovery")
                try await withReviewGitRoots(provider) { fixture, endpoint, roots in
                    let context = fixture.contextA
                    let tabID = UUID()
                    try Self.appendBackgroundTab(tabID, to: context)
                    if row.inAgentSessionTab {
                        try attachUnhydratedAgentSession(to: tabID, in: context)
                    }
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                    await Self.seedSelection([roots.fileB], tabID: tabID, context: context)
                    let frozenContexts = try Self.captureFrozenDiscoveryContexts(provider, server: context.window.mcpServer)
                    Self.prepareSyntheticContextBuilderRun(context, receipts: ContextBuilderCommitReceipts())

                    if row.inAgentSessionTab {
                        try await Self.callContextBuilder(endpoint, instructions: "Review the change.", contextID: tabID)
                    } else {
                        try await Self.bindTab(tabID, endpoint: endpoint, context: context)
                        try await Self.callContextBuilder(endpoint, instructions: "Review the change.")
                    }

                    XCTAssertEqual(frozenContexts.values.count, 1, row.label)
                    let frozen = try XCTUnwrap(frozenContexts.values.first, row.label)
                    XCTAssertEqual(frozen.tabID, tabID, row.label)
                    let resolution = try XCTUnwrap(
                        MCPServerViewModel.implicitContextBuilderGitTarget(for: .init(snapshot: frozen, source: .runInstall)),
                        row.label
                    )
                    let repositories = try await roots.descriptors()
                    let admission = try await MCPContextBuilderGitReviewPolicy().admit(
                        resolution: resolution,
                        hasExplicitSelector: false,
                        requestsArtifactPublication: false,
                        operation: .status,
                        allRepositories: [repositories.a, repositories.b],
                        store: context.window.workspaceFileContextStore
                    )
                    XCTAssertEqual(admission.implicitRepositories, [repositories.b], row.label)

                    // A selector such as `@main` is relative to the frozen checkout, and to no other one if that is gone.
                    XCTAssertEqual(try admission.frozenDefaultRepository(), repositories.b, row.label)
                    let withoutCheckout = try await MCPContextBuilderGitReviewPolicy().admit(
                        resolution: resolution,
                        hasExplicitSelector: true,
                        requestsArtifactPublication: false,
                        operation: .status,
                        allRepositories: [repositories.a],
                        store: context.window.workspaceFileContextStore
                    )
                    XCTAssertThrowsError(try withoutCheckout.frozenDefaultRepository(), row.label) { error in
                        XCTAssertEqual(
                            error.localizedDescription,
                            "A frozen Context Builder Git checkout identity changed. Name a repository with repo_key, or with a "
                                + "root's name in repo_root, and omit artifacts."
                        )
                    }
                }
            }
        }

        /// With no files selected, a `context_builder` call from outside Agent Mode still runs, and
        /// discovery's `git` calls must name a repository: an implicit call or an artifact
        /// publication is refused, and an explicit inspection that publishes nothing is admitted.
        func testDeferredOutsideReviewRequiresExplicitInspection() async throws {
            let provider = ContextBuilderRoutedReplyProvider(reply: "deferred-review-discovery")
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                let tabID = UUID()
                try Self.appendBackgroundTab(tabID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                try await Self.bindTab(tabID, endpoint: endpoint, context: context)
                let frozenContexts = try Self.captureFrozenDiscoveryContexts(provider, server: context.window.mcpServer)
                Self.prepareSyntheticContextBuilderRun(context, receipts: ContextBuilderCommitReceipts())

                try await Self.callContextBuilder(endpoint, instructions: "Review the change.")

                let frozen = try XCTUnwrap(frozenContexts.values.first)
                let resolution = try XCTUnwrap(
                    MCPServerViewModel.implicitContextBuilderGitTarget(for: .init(snapshot: frozen, source: .runInstall))
                )
                guard case .deferred = resolution else {
                    return XCTFail("Expected a deferred review target, got \(resolution)")
                }
                let policy = MCPContextBuilderGitReviewPolicy()
                let store = context.window.workspaceFileContextStore
                let refusedCalls: [(label: String, hasExplicitSelector: Bool, publishes: Bool)] = [
                    ("implicit diff", false, false),
                    ("explicit diff that publishes artifacts", true, true)
                ]
                for call in refusedCalls {
                    do {
                        _ = try await policy.admit(
                            resolution: resolution,
                            hasExplicitSelector: call.hasExplicitSelector,
                            requestsArtifactPublication: call.publishes,
                            operation: .diff,
                            allRepositories: [],
                            store: store
                        )
                        XCTFail("\(call.label) was admitted")
                    } catch let error as MCPContextBuilderGitReviewPolicyError {
                        XCTAssertEqual(error, .targetDeferred, call.label)
                    }
                }
                let inspection = try await policy.admit(
                    resolution: resolution,
                    hasExplicitSelector: true,
                    requestsArtifactPublication: false,
                    operation: .diff,
                    allRepositories: [],
                    store: store
                )
                XCTAssertNil(inspection.implicitRepositories)
                XCTAssertNil(inspection.publicationFence)
            }
        }

        /// A review from outside Agent Mode isn't refused when discovery selects files outside the
        /// repository it started from: the tab starts with a file from repository A and discovery
        /// ends with a file from repository B. The review skips final repository authorization, and
        /// the request sent to the provider carries B's uncommitted diff and nothing from A. It
        /// runs in the caller's tab rather than a new one.
        func testOutsideReviewWithForeignStartingSelectionStillRuns() async throws {
            let provider = ContextBuilderRoutedReplyProvider(reply: "foreign-review-discovery")
            try await withReviewGitRoots(provider) { fixture, endpoint, roots in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let server = context.window.mcpServer
                let chatStorage = fixture.rootURL.appendingPathComponent("outside-review-chats", isDirectory: true)
                try FileManager.default.createDirectory(at: chatStorage, withIntermediateDirectories: true)
                await ChatDataService.test_setWorkspaceRootOverride(chatStorage)
                @MainActor
                func restoreChatStorage() async {
                    await context.window.oracleViewModel.drainTrackedAutosaves(for: context.workspaceID)
                    await ChatDataService.test_setWorkspaceRootOverride(nil)
                }

                do {
                    let tabID = UUID()
                    try Self.appendBackgroundTab(tabID, to: context)
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                    await Self.seedSelection([roots.fileA], tabID: tabID, context: context)
                    try await Self.bindTab(tabID, endpoint: endpoint, context: context)
                    let frozenContexts = try Self.captureFrozenDiscoveryContexts(provider, server: server) { _ in
                        await Self.seedSelection([roots.fileB], tabID: tabID, context: context)
                    }
                    let review = ReviewRequestReceipts()
                    server.setOraclePostPackagingTransportOverrideForTesting { message, _ in
                        review.requests.append(message)
                        return (UUID(), Self.completedOracleStream("Reviewed."))
                    }
                    server.setContextBuilderFinalReviewAuthorizationHooksForTesting(
                        before: { review.finalAuthorizationAttempts += 1 },
                        after: nil
                    )
                    context.window.apiSettingsViewModel.isOpenAIKeyValid = true
                    Self.prepareSyntheticContextBuilderRun(
                        context,
                        receipts: ContextBuilderCommitReceipts(),
                        followUpModel: .openaiCustom(name: "outside-review-test")
                    )
                    let tabCount = manager.workspace(withID: context.workspaceID)?.composeTabs.count

                    try await Self.callContextBuilder(endpoint, instructions: "Review the change.", responseType: "review")

                    let frozen = try XCTUnwrap(frozenContexts.values.first)
                    let resolution = try XCTUnwrap(
                        MCPServerViewModel.implicitContextBuilderGitTarget(for: .init(snapshot: frozen, source: .runInstall))
                    )
                    let repositories = try await roots.descriptors()
                    let startingAdmission = try await MCPContextBuilderGitReviewPolicy().admit(
                        resolution: resolution,
                        hasExplicitSelector: false,
                        requestsArtifactPublication: false,
                        operation: .status,
                        allRepositories: [repositories.a, repositories.b],
                        store: context.window.workspaceFileContextStore
                    )
                    XCTAssertEqual(startingAdmission.implicitRepositories, [repositories.a])

                    XCTAssertEqual(review.requests.count, 1)
                    let request = try XCTUnwrap(review.requests.first)
                    let gitDiff = try XCTUnwrap(request.gitDiff)
                    XCTAssertTrue(gitDiff.contains(ReviewGitRoots.uncommittedMarkerB), gitDiff)
                    let packagedText = ([request.systemPrompt, request.fileTree, gitDiff]
                        + request.metaPrompts
                        + request.fileBlocks
                        + request.conversationMessages.map(\.content))
                        .joined(separator: "\n")
                    XCTAssertFalse(packagedText.contains(ReviewGitRoots.uncommittedMarkerA), packagedText)
                    XCTAssertEqual(review.finalAuthorizationAttempts, 0)
                    XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.composeTabs.count, tabCount)
                    XCTAssertEqual(server.tabContextByConnectionID[endpoint.connectionID]?.tabID, tabID)
                } catch {
                    await restoreChatStorage()
                    throw error
                }
                await restoreChatStorage()
            }
        }

        /// A `context_builder` call from outside Agent Mode is refused as superseded when its tab's
        /// source changes while the call is freezing the tab's authority: during worktree
        /// hydration, or after the freeze. Discovery never starts, so it can't read the checkout
        /// of the source the freeze started from.
        func testOutsideFreezeRefusesTabWhoseSourceChangesDuringFreeze() async throws {
            let provider = ContextBuilderRoutedReplyProvider(reply: "superseded-freeze-discovery")
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let server = context.window.mcpServer
                let hydratingTabID = UUID()
                let freezingTabID = UUID()
                try Self.appendBackgroundTab(hydratingTabID, to: context)
                try Self.appendBackgroundTab(freezingTabID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                Self.prepareSyntheticContextBuilderRun(context, receipts: ContextBuilderCommitReceipts())
                let supersededText = try XCTUnwrap(
                    MCPServerViewModel.FileToolAuthorityFailure.superseded.errorDescription
                )
                func assertCallIsSuperseded(_ row: String, contextID: UUID? = nil) async throws {
                    var arguments: [String: Any] = ["instructions": "Review the change.", "response_type": "clarify"]
                    if let contextID {
                        arguments["context_id"] = contextID.uuidString
                    }
                    let response = try await endpoint.callTool(
                        name: MCPWindowToolName.contextBuilder,
                        arguments: arguments,
                        timeoutSeconds: 30
                    )
                    XCTAssertTrue(response.rawJSON.contains("\"isError\":true"), "\(row): \(response.rawJSON)")
                    XCTAssertTrue(response.rawJSON.contains(supersededText), "\(row): \(response.rawJSON)")
                    XCTAssertEqual(provider.userMessages, [], row)
                }

                // Hydration returns bindings the tab's session no longer reports.
                try attachUnhydratedAgentSession(to: hydratingTabID, in: context)
                server.agentWorktreeBindingStateResolver = { _, _ in .hydrated([]) }
                try await assertCallIsSuperseded("hydration", contextID: hydratingTabID)

                try await Self.bindTab(freezingTabID, endpoint: endpoint, context: context)
                let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == context.workspaceID })
                let tabIndex = try XCTUnwrap(
                    manager.workspaces[workspaceIndex].composeTabs.firstIndex { $0.id == freezingTabID }
                )
                server.setContextBuilderAfterTabAuthorityFreezeForTesting {
                    manager.workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = UUID()
                }
                defer { server.setContextBuilderAfterTabAuthorityFreezeForTesting(nil) }
                try await assertCallIsSuperseded("after freeze")
            }
        }

        /// Context Builder calls in a tab that `create_tab` scoped to a worktree read that worktree.
        /// Repository B has a linked worktree whose B.swift differs from the main checkout's and has
        /// its own uncommitted line. A review, a plan, and a question each run in a new scoped tab:
        /// discovery's implicit `git` defaults to the worktree checkout, the request sent to the
        /// provider packages the worktree's file, and the review's diff comes from the worktree.
        /// The visible tab doesn't change, and no Agent session or workspace is created. After the
        /// user switches tabs, an `oracle_send` follow-up on the review's chat from a new connection
        /// packages the worktree's file and diff again.
        func testScopedBackgroundTabFeedsContextBuilderAndOracleFollowup() async throws {
            try await runScopedWorktreeOracleExportCase(scopePrimaryRoot: false)
        }

        func testScopedPrimaryExportsReportTheWrittenFile() async throws {
            try await runScopedWorktreeOracleExportCase(scopePrimaryRoot: true)
        }

        private func runScopedWorktreeOracleExportCase(scopePrimaryRoot: Bool) async throws {
            let worktreeContentMarker = "SCOPED_TAB_WORKTREE_CONTENT"
            let worktreeUncommittedMarker = "SCOPED_TAB_WORKTREE_UNCOMMITTED"
            let answer = "Answered."
            let provider = ContextBuilderRoutedReplyProvider(reply: "scoped-tab-discovery")
            try await withReviewGitRoots(provider) { fixture, endpoint, roots in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let server = context.window.mcpServer
                let worktreeRoot = roots.repositories.sandbox
                    .appendingPathComponent("repository-b-scoped", isDirectory: true)
                try roots.repositories.runGit(
                    ["worktree", "add", "-b", "scoped-review", worktreeRoot.path],
                    at: roots.rootB
                )
                try roots.repositories.write(
                    "// repository B worktree \(worktreeContentMarker)\n// \(worktreeUncommittedMarker)\n",
                    to: "B.swift",
                    at: worktreeRoot
                )
                let chatStorage = fixture.rootURL.appendingPathComponent("scoped-tab-chats", isDirectory: true)
                try FileManager.default.createDirectory(at: chatStorage, withIntermediateDirectories: true)
                await ChatDataService.test_setWorkspaceRootOverride(chatStorage)
                let previousShowModelPresets = GlobalSettingsStore.shared.mcpShowModelPresets()
                var follower: PersistentMCPTestEndpoint?
                @MainActor
                func restoreSharedState() async {
                    if let follower {
                        await Self.cleanupEndpoint(follower, manager: fixture.networkManager)
                    }
                    GlobalSettingsStore.shared.setMCPShowModelPresets(previousShowModelPresets, commit: false)
                    await context.window.oracleViewModel.drainTrackedAutosaves(for: context.workspaceID)
                    await ChatDataService.test_setWorkspaceRootOverride(nil)
                }

                do {
                    // Only a binding that replaces the workspace's first root changes the returned export path.
                    var reorderedWorkspace: (index: Int, original: [String])?
                    if scopePrimaryRoot {
                        let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == context.workspaceID })
                        let originalRepoPaths = manager.workspaces[workspaceIndex].repoPaths
                        manager.workspaces[workspaceIndex].repoPaths = [roots.rootB.path]
                            + originalRepoPaths.filter { $0 != roots.rootB.path }
                        reorderedWorkspace = (workspaceIndex, originalRepoPaths)
                    }
                    defer {
                        if let reorderedWorkspace {
                            manager.workspaces[reorderedWorkspace.index].repoPaths = reorderedWorkspace.original
                        }
                    }

                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let requests = ReviewRequestReceipts()
                    server.setOraclePostPackagingTransportOverrideForTesting { message, _ in
                        requests.requests.append(message)
                        return (UUID(), Self.completedOracleStream(answer))
                    }
                    context.window.apiSettingsViewModel.isOpenAIKeyValid = true
                    Self.prepareSyntheticContextBuilderRun(
                        context,
                        receipts: ContextBuilderCommitReceipts(),
                        followUpModel: .openaiCustom(name: "scoped-tab-test")
                    )
                    let workspaceIDs = manager.workspaces.map(\.id)
                    let visibleTabID = manager.workspace(withID: context.workspaceID)?.activeComposeTabID
                    let repositories = try await roots.descriptors()
                    let resolvedWorktree = await VCSService.shared.resolveRepo(from: worktreeRoot)
                    let worktreeRepository = try GitRepoDescriptor(rootURL: XCTUnwrap(resolvedWorktree).rootURL)
                    let promptExportsDirectory = (scopePrimaryRoot ? worktreeRoot : context.rootURL)
                        .appendingPathComponent("prompt-exports").path
                    func packagedText(_ request: AIMessage) -> String {
                        ([request.systemPrompt, request.fileTree, request.gitDiff ?? ""]
                            + request.metaPrompts
                            + request.fileBlocks
                            + request.conversationMessages.map(\.content))
                            .joined(separator: "\n")
                    }
                    var followUpChat: (chatID: String, tabID: UUID)?
                    var firstExportPath: String?

                    for responseType in scopePrimaryRoot ? ["question"] : ["review", "plan", "question"] {
                        let created = try await endpoint.callTool(
                            name: "manage_workspaces",
                            arguments: [
                                "action": "create_tab",
                                "worktree": "scoped-review",
                                "worktree_repo_root": roots.rootB.path,
                                "window_id": context.window.windowID,
                                "_rawJSON": true
                            ]
                        )
                        let summaries = try Self.toolResultObject(created)["tabs"] as? [[String: Any]]
                        let tabID = try XCTUnwrap(
                            (summaries?.first?["id"] as? String).flatMap(UUID.init(uuidString:)),
                            "\(responseType): \(created.rawJSON)"
                        )
                        XCTAssertEqual(server.tabContextByConnectionID[endpoint.connectionID]?.tabID, tabID, responseType)
                        await Self.seedSelection([roots.fileB], tabID: tabID, context: context)
                        let frozenContexts = try Self.captureFrozenDiscoveryContexts(provider, server: server)
                        requests.requests.removeAll()

                        let built = try await Self.callContextBuilder(
                            endpoint,
                            instructions: "Check the change.",
                            responseType: responseType,
                            exportResponse: scopePrimaryRoot
                        )
                        if responseType == "review" {
                            let review = try Self.toolResultObject(built)["review"] as? [String: Any]
                            followUpChat = try (XCTUnwrap(review?["chat_id"] as? String, built.rawJSON), tabID)
                        }
                        if scopePrimaryRoot {
                            let builtObject = try Self.toolResultObject(built)
                            firstExportPath = try Self.assertExportReportsWrittenFile(
                                builtObject,
                                promptExportsDirectory: promptExportsDirectory,
                                contains: answer
                            )
                            let plan = try XCTUnwrap(builtObject["plan"] as? [String: Any], built.rawJSON)
                            followUpChat = try (XCTUnwrap(plan["chat_id"] as? String, built.rawJSON), tabID)
                            continue
                        }

                        let frozen = try XCTUnwrap(frozenContexts.values.first, responseType)
                        XCTAssertEqual(frozen.tabID, tabID, responseType)
                        let resolution = try XCTUnwrap(
                            MCPServerViewModel.implicitContextBuilderGitTarget(
                                for: .init(snapshot: frozen, source: .runInstall)
                            ),
                            responseType
                        )
                        let admission = try await MCPContextBuilderGitReviewPolicy().admit(
                            resolution: resolution,
                            hasExplicitSelector: false,
                            requestsArtifactPublication: false,
                            operation: .status,
                            allRepositories: [repositories.a, repositories.b, worktreeRepository],
                            store: context.window.workspaceFileContextStore
                        )
                        XCTAssertEqual(admission.implicitRepositories, [worktreeRepository], responseType)

                        XCTAssertEqual(requests.requests.count, 1, responseType)
                        let request = try XCTUnwrap(requests.requests.first, responseType)
                        let text = packagedText(request)
                        XCTAssertTrue(text.contains(worktreeContentMarker), "\(responseType): \(text)")
                        XCTAssertFalse(text.contains(ReviewGitRoots.uncommittedMarkerB), "\(responseType): \(text)")
                        if responseType == "review" {
                            let gitDiff = try XCTUnwrap(request.gitDiff, responseType)
                            XCTAssertTrue(gitDiff.contains(worktreeUncommittedMarker), gitDiff)
                        }
                        let tab = try XCTUnwrap(manager.composeTab(with: tabID), responseType)
                        XCTAssertNil(tab.activeAgentSessionID, responseType)
                        XCTAssertEqual(
                            tab.worktreeScope?.bindingState.bindings?.map(\.source),
                            [MCPWorktreeBindingResolver.tabScopeBindingSource],
                            responseType
                        )
                    }
                    XCTAssertEqual(manager.workspaces.map(\.id), workspaceIDs)
                    XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, visibleTabID)

                    let chat = try XCTUnwrap(followUpChat)
                    let switchedTabID = UUID()
                    try Self.appendBackgroundTab(switchedTabID, to: context)
                    await context.window.promptManager.switchComposeTab(switchedTabID)
                    GlobalSettingsStore.shared.setMCPShowModelPresets(false, commit: false)
                    context.window.promptManager.planningModelName = AIModel.openaiCustom(name: "scoped-tab-test").rawValue
                    let newConnection = try await PersistentMCPTestEndpoint.make(
                        label: "scoped-tab-follow-up",
                        networkManager: fixture.networkManager
                    )
                    follower = newConnection
                    requests.requests.removeAll()

                    var followUpArguments: [String: Any] = [
                        "chat_id": chat.chatID,
                        "message": "Check the change again.",
                        "export_response": true,
                        "_windowID": context.window.windowID,
                        "_rawJSON": true
                    ]
                    if !scopePrimaryRoot {
                        followUpArguments["mode"] = "review"
                    }

                    let followUp = try await newConnection.callTool(
                        name: MCPWindowToolName.oracleSend,
                        arguments: followUpArguments,
                        timeoutSeconds: 30
                    )

                    XCTAssertFalse(followUp.rawJSON.contains("\"isError\":true"), followUp.rawJSON)
                    XCTAssertEqual(requests.requests.count, 1)
                    let followUpExportPath = try Self.assertExportReportsWrittenFile(
                        Self.toolResultObject(followUp),
                        promptExportsDirectory: promptExportsDirectory,
                        contains: answer
                    )
                    if scopePrimaryRoot {
                        XCTAssertNotEqual(followUpExportPath, try XCTUnwrap(firstExportPath))
                    } else {
                        XCTAssertEqual(server.tabContextByConnectionID[newConnection.connectionID]?.tabID, chat.tabID)
                        let followUpRequest = try XCTUnwrap(requests.requests.first)
                        let followUpText = packagedText(followUpRequest)
                        XCTAssertTrue(followUpText.contains(worktreeContentMarker), followUpText)
                        XCTAssertFalse(followUpText.contains(ReviewGitRoots.uncommittedMarkerB), followUpText)
                        let followUpDiff = try XCTUnwrap(followUpRequest.gitDiff)
                        XCTAssertTrue(followUpDiff.contains(worktreeUncommittedMarker), followUpDiff)
                        XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, switchedTabID)
                    }
                } catch {
                    await restoreSharedState()
                    throw error
                }
                await restoreSharedState()
            }
        }

        /// An `oracle_send` follow-up on a chat whose tab was closed is refused before anything is
        /// packaged or sent. The caller stays bound to its own tab, that tab's selection doesn't
        /// change, and the chat isn't moved to the caller's tab. The refusal's advice, `new_chat`,
        /// then starts a new chat in the caller's tab, with or without the old `chat_id`.
        func testOracleFollowupRefusesWhenChatTabIsGone() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let server = context.window.mcpServer
                let chatTabID = UUID()
                let callerTabID = UUID()
                let chatStorage = fixture.rootURL.appendingPathComponent("gone-tab-chats", isDirectory: true)
                try FileManager.default.createDirectory(at: chatStorage, withIntermediateDirectories: true)
                await ChatDataService.test_setWorkspaceRootOverride(chatStorage)
                let previousShowModelPresets = GlobalSettingsStore.shared.mcpShowModelPresets()
                GlobalSettingsStore.shared.setMCPShowModelPresets(false, commit: false)
                @MainActor
                func restoreSharedState() async {
                    GlobalSettingsStore.shared.setMCPShowModelPresets(previousShowModelPresets, commit: false)
                    await context.window.oracleViewModel.drainTrackedAutosaves(for: context.workspaceID)
                    await ChatDataService.test_setWorkspaceRootOverride(nil)
                }

                do {
                    try Self.appendBackgroundTab(chatTabID, to: context)
                    try Self.appendBackgroundTab(callerTabID, to: context)
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                    let requests = ReviewRequestReceipts()
                    server.setOraclePostPackagingTransportOverrideForTesting { message, _ in
                        requests.requests.append(message)
                        return (UUID(), Self.completedOracleStream("Answered."))
                    }
                    context.window.apiSettingsViewModel.isOpenAIKeyValid = true
                    context.window.promptManager.planningModelName = AIModel.openaiCustom(name: "gone-tab-test").rawValue

                    try await Self.bindTab(chatTabID, endpoint: endpoint, context: context)
                    let started = try await endpoint.callTool(
                        name: MCPWindowToolName.oracleSend,
                        arguments: ["message": "Start.", "new_chat": true, "_rawJSON": true],
                        timeoutSeconds: 30
                    )
                    let chatID = try XCTUnwrap(Self.toolResultObject(started)["chat_id"] as? String, started.rawJSON)
                    let chat = try XCTUnwrap(context.window.oracleViewModel.resolveSession(id: chatID))
                    XCTAssertEqual(chat.composeTabID, chatTabID)
                    XCTAssertEqual(requests.requests.count, 1)

                    await context.window.promptManager.closeComposeTab(chatTabID)
                    XCTAssertNil(manager.composeTab(with: chatTabID))
                    await Self.seedSelection([context.fileURL], tabID: callerTabID, context: context)
                    try await Self.bindTab(callerTabID, endpoint: endpoint, context: context)
                    let callerSelection = manager.composeTab(with: callerTabID)?.selection
                    let visibleTabID = manager.workspace(withID: context.workspaceID)?.activeComposeTabID
                    requests.requests.removeAll()

                    let followUp = try await endpoint.callTool(
                        name: MCPWindowToolName.oracleSend,
                        arguments: ["chat_id": chatID, "message": "Follow up."],
                        timeoutSeconds: 30
                    )

                    XCTAssertTrue(followUp.rawJSON.contains("\"isError\":true"), followUp.rawJSON)
                    let refusal = try Self.toolResultText(followUp)
                    XCTAssertTrue(refusal.contains(MCPServerViewModel.oracleChatTabGoneMessage(chatID: chatID)), refusal)
                    XCTAssertEqual(requests.requests.count, 0)
                    XCTAssertEqual(server.tabContextByConnectionID[endpoint.connectionID]?.tabID, callerTabID)
                    XCTAssertEqual(manager.composeTab(with: callerTabID)?.selection, callerSelection)
                    XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, visibleTabID)
                    XCTAssertEqual(context.window.oracleViewModel.resolveSession(id: chatID)?.composeTabID, chatTabID)

                    let newChatCalls: [(label: String, arguments: [String: Any])] = [
                        ("advised arguments", ["message": "Start over.", "new_chat": true]),
                        ("with the old chat_id", ["chat_id": chatID, "message": "Start over.", "new_chat": true])
                    ]
                    for call in newChatCalls {
                        requests.requests.removeAll()
                        var arguments = call.arguments
                        arguments["_rawJSON"] = true
                        let started = try await endpoint.callTool(
                            name: MCPWindowToolName.oracleSend,
                            arguments: arguments,
                            timeoutSeconds: 30
                        )

                        XCTAssertFalse(started.rawJSON.contains("\"isError\":true"), "\(call.label): \(started.rawJSON)")
                        let newChatID = try XCTUnwrap(
                            Self.toolResultObject(started)["chat_id"] as? String,
                            "\(call.label): \(started.rawJSON)"
                        )
                        XCTAssertNotEqual(newChatID, chatID, call.label)
                        XCTAssertEqual(
                            context.window.oracleViewModel.resolveSession(id: newChatID)?.composeTabID,
                            callerTabID,
                            call.label
                        )
                        XCTAssertEqual(requests.requests.count, 1, call.label)
                        XCTAssertEqual(server.tabContextByConnectionID[endpoint.connectionID]?.tabID, callerTabID, call.label)
                        XCTAssertEqual(
                            context.window.oracleViewModel.resolveSession(id: chatID)?.composeTabID,
                            chatTabID,
                            call.label
                        )
                    }
                } catch {
                    await restoreSharedState()
                    throw error
                }
                await restoreSharedState()
            }
        }

        func testPromptAndWorkspaceSnapshotUseUnstoredEditorText() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let server = context.window.mcpServer
                let editor = context.window.promptManager

                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, context.tabID)
                let stored = try await endpoint.callTool(
                    name: MCPWindowToolName.prompt,
                    arguments: ["op": "set", "text": "stored prompt"]
                )
                XCTAssertFalse(stored.rawJSON.contains("\"isError\":true"), stored.rawJSON)

                // Nothing suspends between the edit and these checks, so the app can't store the edit first.
                editor.promptText = "unstored edit"
                let bound = try XCTUnwrap(server.tabContextByConnectionID[endpoint.connectionID])
                let refreshed = try server.refreshingPromptText(in: bound, toolName: MCPWindowToolName.prompt)
                XCTAssertEqual(refreshed.promptText, "unstored edit")
                XCTAssertEqual(bound.promptText, "stored prompt")
                XCTAssertEqual(manager.composeTab(with: context.tabID)?.promptText, "stored prompt")

                // The app may store the edit during these calls. The answers have the same text either way.
                let read = try await Self.promptGetText(endpoint)
                XCTAssertEqual(read, "unstored edit")
                let snapshot = try await endpoint.callTool(
                    name: MCPWindowToolName.workspaceContext,
                    arguments: ["include": ["prompt"], "_rawJSON": true]
                )
                XCTAssertEqual(try Self.toolResultObject(snapshot)["prompt"] as? String, "unstored edit")
                XCTAssertEqual(editor.promptText, "unstored edit")
            }
        }

        func testBackgroundPromptAppendKeepsNewerTextFromAnotherConnection() async throws {
            try await withLeasedFixture { fixture, staleCaller in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let server = context.window.mcpServer
                let networkManager = fixture.networkManager
                let backgroundTabID = UUID()
                let writer = try await PersistentMCPTestEndpoint.make(label: "prompt-writer", networkManager: networkManager)
                @MainActor
                func cleanupWriter() async {
                    await Self.cleanupEndpoint(writer, manager: networkManager)
                    await networkManager.debugSetDomainPeerIdentityForTesting(connectionID: writer.connectionID, identity: nil)
                }

                do {
                    try Self.appendBackgroundTab(backgroundTabID, promptText: "original", to: context)
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: staleCaller, bindTab: false)
                    await networkManager.debugSetDomainPeerIdentityForTesting(
                        connectionID: writer.connectionID,
                        identity: .verified(processID: Int(getpid()), fingerprint: "test:verified:prompt-writer")
                    )
                    for endpoint in [staleCaller, writer] {
                        try await Self.bindTab(backgroundTabID, endpoint: endpoint, context: context)
                        XCTAssertEqual(server.tabContextByConnectionID[endpoint.connectionID]?.promptText, "original")
                    }
                    let visibleTabID = manager.workspace(withID: context.workspaceID)?.activeComposeTabID
                    XCTAssertNotEqual(visibleTabID, backgroundTabID)
                    let visibleEditorText = context.window.promptManager.promptText

                    // The writer's change is stored without publishing a snapshot, so the stale caller's
                    // copy of the tab keeps the old text.
                    let newer = try await writer.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "newer text"]
                    )
                    XCTAssertFalse(newer.rawJSON.contains("\"isError\":true"), newer.rawJSON)
                    XCTAssertEqual(manager.composeTab(with: backgroundTabID)?.promptText, "newer text")
                    XCTAssertEqual(server.tabContextByConnectionID[staleCaller.connectionID]?.promptText, "original")

                    // No read or rebind on the stale caller before it appends.
                    let appended = try await staleCaller.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "append", "text": " + appended", "_rawJSON": true]
                    )
                    XCTAssertFalse(appended.rawJSON.contains("\"isError\":true"), appended.rawJSON)
                    XCTAssertEqual(try Self.promptReplyText(appended), "newer text + appended")
                    XCTAssertEqual(manager.composeTab(with: backgroundTabID)?.promptText, "newer text + appended")
                    XCTAssertEqual(
                        server.tabContextByConnectionID[staleCaller.connectionID]?.promptText,
                        "newer text + appended"
                    )
                    for endpoint in [staleCaller, writer] {
                        XCTAssertEqual(server.tabContextByConnectionID[endpoint.connectionID]?.tabID, backgroundTabID)
                    }
                    XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.activeComposeTabID, visibleTabID)
                    XCTAssertEqual(context.window.promptManager.promptText, visibleEditorText)
                } catch {
                    await cleanupWriter()
                    throw error
                }
                await cleanupWriter()
            }
        }

        func testPromptCaptureKeepsExactOwnerAcrossRebindAndRejectsMissingOwner() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let server = context.window.mcpServer
                let editor = context.window.promptManager
                let connectionID = endpoint.connectionID
                let windowID = context.window.windowID
                let originalWorkspaceID = context.workspaceID
                let closedTabID = UUID()
                let movedTabID = UUID()
                let visibleTabID = UUID()
                var visibleWorkspace = WorkspaceModel(
                    name: "Visible",
                    repoPaths: [],
                    composeTabs: [ComposeTabState(id: visibleTabID, name: "Visible", promptText: "visible prompt")],
                    activeComposeTabID: visibleTabID
                )
                visibleWorkspace.isEphemeral = true
                let visibleWorkspaceID = visibleWorkspace.id

                // Appends through the connection's binding, running `change` after the call resolves its tab
                // and before it commits.
                @MainActor
                func append(
                    _ operationID: String,
                    during change: @escaping @MainActor @Sendable () async -> Void
                ) async throws -> PersistentMCPTestRPCResponse {
                    server.setBeforeTabContextMutationCommitForTesting(change)
                    defer { server.setBeforeTabContextMutationCommitForTesting(nil) }
                    return try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "append", "text": " + appended", "operation_id": operationID, "_rawJSON": true]
                    )
                }

                // The append failed with the missing-tab error, and the mutation journal records it as
                // failed before its commit.
                @MainActor
                func assertBoundTabUnavailable(
                    _ response: PersistentMCPTestRPCResponse,
                    operationID: String,
                    _ label: String
                ) async throws {
                    XCTAssertTrue(response.rawJSON.contains("\"isError\":true"), "\(label): \(response.rawJSON)")
                    XCTAssertTrue(
                        response.rawJSON.contains("The bound tab is no longer available for prompt"),
                        "\(label): \(response.rawJSON)"
                    )
                    let record = try await Self.journalRecord(operationID: operationID)
                    XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.failedBeforeCommit.rawValue, label)
                }

                @MainActor
                func restoreWorkspaces() async {
                    try? await Self.activateWorkspace(for: context)
                    manager.workspaces.removeAll { $0.id == visibleWorkspaceID }
                }

                do {
                    try Self.appendBackgroundTab(closedTabID, promptText: "closed tab text", to: context)
                    try Self.appendBackgroundTab(movedTabID, promptText: "moved tab text", to: context)
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                    manager.workspaces.append(visibleWorkspace)

                    // A tab that goes missing while the append is in flight, before it commits, fails the append
                    // with nothing written.
                    // Closed: closing the tab purges the connection's binding.
                    try await Self.bindTab(closedTabID, endpoint: endpoint, context: context)
                    let closedOperationID = "exact-owner-closed-\(UUID().uuidString)"
                    let closed = try await append(closedOperationID) { await editor.closeComposeTab(closedTabID) }
                    try await assertBoundTabUnavailable(closed, operationID: closedOperationID, "closed")
                    XCTAssertNil(manager.composeTab(with: closedTabID), "closed")
                    XCTAssertNil(server.tabContextByConnectionID[connectionID], "closed")

                    // Moved: the tab's ID now names a tab in another workspace, which the call doesn't follow.
                    try await Self.bindTab(movedTabID, endpoint: endpoint, context: context)
                    let movedOperationID = "exact-owner-moved-\(UUID().uuidString)"
                    let moved = try await append(movedOperationID) {
                        guard let sourceIndex = manager.workspaces.firstIndex(where: { $0.id == originalWorkspaceID }),
                              let destinationIndex = manager.workspaces.firstIndex(where: { $0.id == visibleWorkspaceID }),
                              let tab = manager.workspaces[sourceIndex].composeTabs.first(where: { $0.id == movedTabID })
                        else { return XCTFail("moved: the tab to move is missing") }
                        manager.workspaces[sourceIndex].composeTabs.removeAll { $0.id == movedTabID }
                        manager.workspaces[destinationIndex].composeTabs.append(tab)
                    }
                    try await assertBoundTabUnavailable(moved, operationID: movedOperationID, "moved")
                    XCTAssertEqual(
                        manager.workspace(withID: visibleWorkspaceID)?.composeTabs.first { $0.id == movedTabID }?.promptText,
                        "moved tab text"
                    )
                    XCTAssertEqual(
                        manager.workspace(withID: originalWorkspaceID)?.composeTabs.contains { $0.id == movedTabID },
                        false
                    )
                    XCTAssertEqual(server.tabContextByConnectionID[connectionID]?.promptText, "moved tab text")

                    // Rebound: the original tab is the active tab of a workspace the window no longer shows, and
                    // the connection binds the visible tab while the append is in flight.
                    try await Self.bindTab(context.tabID, endpoint: endpoint, context: context)
                    let original = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "original tab text"]
                    )
                    XCTAssertFalse(original.rawJSON.contains("\"isError\":true"), original.rawJSON)
                    let shown = try XCTUnwrap(manager.workspace(withID: visibleWorkspaceID))
                    await MCPWindowTestSupport.activateWorkspace(shown, in: context.window, reason: Self.activationReason)
                    XCTAssertEqual(manager.activeWorkspaceID, visibleWorkspaceID)
                    XCTAssertEqual(editor.promptText, "visible prompt")
                    let rebound = try await append("exact-owner-rebound-\(UUID().uuidString)") {
                        do {
                            try server.bindTabForConnection(
                                connectionID: connectionID,
                                clientName: endpoint.clientName,
                                tabID: visibleTabID,
                                workspaceID: visibleWorkspaceID,
                                windowID: windowID
                            )
                        } catch {
                            XCTFail("rebound: \(error)")
                        }
                    }
                    XCTAssertFalse(rebound.rawJSON.contains("\"isError\":true"), rebound.rawJSON)
                    XCTAssertEqual(try Self.promptReplyText(rebound), "original tab text + appended")
                    XCTAssertEqual(manager.composeTab(with: context.tabID)?.promptText, "original tab text + appended")
                    XCTAssertEqual(server.tabContextByConnectionID[connectionID]?.tabID, visibleTabID)
                    XCTAssertEqual(server.tabContextByConnectionID[connectionID]?.promptText, "visible prompt")
                    XCTAssertEqual(manager.composeTab(with: visibleTabID)?.promptText, "visible prompt")
                    XCTAssertEqual(editor.promptText, "visible prompt")
                } catch {
                    await restoreWorkspaces()
                    throw error
                }
                await restoreWorkspaces()
            }
        }

        func testPromptMutationTimedOutBeforeCommitIsNotAppliedAndDetaches() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let manager = fixture.networkManager
                let clock = MCPExportWatchdogManualClock()
                let gate = MCPExecutionIgnoringCancellationGate()
                let recorder = MCPExecutionTraceRecorder()
                let operationID = "prompt-detach-\(UUID().uuidString)"
                var responseTask: Task<PersistentMCPTestRPCResponse, Error>?

                MCPToolExecutionTracer.setTestSink { recorder.append($0) }
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let before = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "before timeout"]
                    )
                    XCTAssertFalse(before.rawJSON.contains("\"isError\":true"), before.rawJSON)
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    // Hold the real provider after its tab context resolves and before it commits,
                    // ignoring cancellation, so the deadline lands while nothing has been published.
                    context.window.mcpServer.setBeforeTabContextMutationCommitForTesting {
                        await gate.enterAndWait()
                    }
                    let activeResponseTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: [
                                "op": "set",
                                "text": "late text",
                                "operation_id": operationID,
                                "_rawJSON": true
                            ]
                        )
                    }
                    responseTask = activeResponseTask
                    try await gate.waitUntilEntered(count: 1)
                    try await clock.waitForSleeperCount(1)
                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolExecutionDeadline)
                    try await clock.waitForSleeperCount(1)
                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)

                    let response = try await activeResponseTask.value
                    responseTask = nil
                    let payload = try Self.toolResultObject(response)
                    XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                    XCTAssertEqual(payload["settlement"] as? String, "detached")
                    XCTAssertEqual(payload["mutation_state"] as? String, "not_applied")
                    XCTAssertEqual(payload["operation_id"] as? String, operationID)
                    XCTAssertEqual(payload["retryable"] as? Bool, true)
                    let isTerminal = await manager.debugIsExecutionWatchdogTerminal(connectionID: endpoint.connectionID)
                    XCTAssertFalse(isTerminal)
                    let events = recorder.snapshot().filter {
                        $0.connectionID == endpoint.connectionID && $0.toolName == MCPWindowToolName.prompt
                    }
                    XCTAssertTrue(events.contains { $0.phase == .deadlineExpired && $0.mutationState == .notApplied })
                    XCTAssertTrue(events.contains { $0.phase == .cleanupGraceExpired })
                    XCTAssertFalse(events.contains { $0.phase == .connectionForceDisconnectRequested })

                    context.window.mcpServer.setBeforeTabContextMutationCommitForTesting(nil)
                    let probe = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "get"]
                    )
                    XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)

                    // Released, the escaped provider finds its commit revoked: the journal records a
                    // before-commit cancellation and the prompt keeps its earlier text.
                    await gate.release()
                    let settled = await Self.waitForJournalStatus(.cancelledBeforeCommit, operationID: operationID)
                    XCTAssertTrue(settled)
                    XCTAssertEqual(
                        context.window.workspaceManager.composeTab(with: context.tabID)?.promptText,
                        "before timeout"
                    )

                    MCPToolExecutionTracer.setTestSink(nil)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    responseTask?.cancel()
                    await gate.release()
                    if let responseTask {
                        _ = try? await responseTask.value
                    }
                    context.window.mcpServer.setBeforeTabContextMutationCommitForTesting(nil)
                    MCPToolExecutionTracer.setTestSink(nil)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// A capped window recovers on the next call while its two stuck prompt changes are still held. The
        /// window shows the recovery until they finish, and once released they publish nothing, so the change
        /// made after the recovery stays.
        func testCappedWindowRecoversWhileStuckPromptChangesStayHeldAndNeverPublish() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let windowID = context.window.windowID
                let manager = fixture.networkManager
                let clock = MCPExportWatchdogManualClock()
                let gate = MCPExecutionIgnoringCancellationGate()
                let operationIDs = (0 ..< 2).map { "prompt-capped-\($0)-\(UUID().uuidString)" }
                var stuckCalls: [Task<PersistentMCPTestRPCResponse, Error>] = []

                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    context.window.mcpServer.setBeforeTabContextMutationCommitForTesting {
                        await gate.enterAndWait()
                    }

                    // The first stuck change detaches. Once the recovery horizon releases it, the second one
                    // runs and detaches too, which caps the window.
                    for (index, operationID) in operationIDs.enumerated() {
                        if index > 0 {
                            try await clock.advanceWithoutWakingSleepers(by: MCPCodeStructureSettlementRegistry.recoveryHorizon)
                        }
                        stuckCalls.append(Task {
                            try await endpoint.callTool(
                                name: MCPWindowToolName.prompt,
                                arguments: [
                                    "op": "set",
                                    "text": "stuck \(index)",
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        })
                        try await gate.waitUntilEntered(count: index + 1)
                        try await clock.waitForSleeperCount(1)
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolExecutionDeadline)
                        try await clock.waitForSleeperCount(1)
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)
                        let payload = try await Self.toolResultObject(stuckCalls[index].value)
                        XCTAssertEqual(payload["settlement"] as? String, "detached")
                    }
                    let capped = await manager.debugCodeStructureSettlementDiagnostics(windowID: windowID)
                    XCTAssertEqual(capped.counts, .init(activeCount: 2, detachedCount: 2, releasedCount: 1))
                    XCTAssertEqual(capped.blockingCount, 1)

                    context.window.mcpServer.setBeforeTabContextMutationCommitForTesting(nil)
                    let recovering = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": "after recovery"]
                    )
                    XCTAssertFalse(recovering.rawJSON.contains("\"isError\":true"), recovering.rawJSON)
                    let recovered = await manager.debugCodeStructureSettlementDiagnostics(windowID: windowID)
                    XCTAssertEqual(
                        recovered.counts,
                        .init(activeCount: 2, detachedCount: 2, releasedCount: 0, quarantinedCount: 2)
                    )
                    XCTAssertEqual(recovered.blockingCount, 0)
                    let notice = context.window.mcpServer.codeStructureSettlementLimitNotice
                    if case let .recovered(callCount, _) = notice?.kind {
                        XCTAssertEqual(callCount, 2)
                    } else {
                        XCTFail("Expected the recovery notice, got \(String(describing: notice))")
                    }

                    await gate.release()
                    for operationID in operationIDs {
                        let settled = await Self.waitForJournalStatus(.cancelledBeforeCommit, operationID: operationID)
                        XCTAssertTrue(settled, operationID)
                    }
                    await manager.debugAwaitCodeStructureSettlementDrain(windowID: windowID)
                    XCTAssertEqual(
                        context.window.workspaceManager.composeTab(with: context.tabID)?.promptText,
                        "after recovery"
                    )
                    let noticeCleared = await Self.waitUntil {
                        context.window.mcpServer.codeStructureSettlementLimitNotice == nil
                    }
                    XCTAssertTrue(noticeCleared)

                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await gate.release()
                    for call in stuckCalls {
                        call.cancel()
                        _ = try? await call.value
                    }
                    context.window.mcpServer.setBeforeTabContextMutationCommitForTesting(nil)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testWindowExclusiveCallsShareOneAdmissionDeadline() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let recorder = MCPExecutionTraceRecorder()
                var heldEdit: HeldEdit?
                var queuedEndpoint: PersistentMCPTestEndpoint?

                MCPToolExecutionTracer.setTestSink { recorder.append($0) }
                do {
                    let held = try await Self.startHeldEdit(fixture)
                    heldEdit = held
                    let queued = try await Self.makeAgentRunEndpoint(fixture, label: "queued-exclusive")
                    queuedEndpoint = queued

                    // Two exclusive calls arrive together: the first waits for the window's exclusive slot
                    // and the second waits behind it in its connection's lane. Both spend one budget.
                    let queuedCalls = (0 ..< 2).map { _ in
                        Task {
                            try await queued.callTool(
                                name: MCPWindowToolName.manageSelection,
                                arguments: ["op": "get", "_rawJSON": true],
                                timeoutSeconds: 30
                            )
                        }
                    }
                    try await held.clock.waitForSleeperCount(3)
                    try await held.clock.advanceSleeper(expected: MCPTimeoutPolicy.windowExclusiveAdmissionTimeout)
                    var payloadsByStage: [String: [String: Any]] = [:]
                    for call in queuedCalls {
                        let payload = try await Self.toolResultObject(call.value)
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_admission_timeout")
                        XCTAssertEqual(payload["mutation_state"] as? String, "not_applied")
                        XCTAssertEqual(payload["retryable"] as? Bool, true)
                        XCTAssertEqual(payload["retry_after_ms"] as? Int, 1000)
                        payloadsByStage[payload["admission_stage"] as? String ?? "missing"] = payload
                    }
                    XCTAssertEqual(Set(payloadsByStage.keys), ["window_exclusive", "connection_lane"])
                    XCTAssertEqual(payloadsByStage["window_exclusive"]?["holder_tool"] as? String, MCPWindowToolName.applyEdits)
                    // The lane wait did not start a second budget once the first call left the queue.
                    XCTAssertEqual(held.clock.currentTime(), MCPTimeoutPolicy.windowExclusiveAdmissionTimeout)
                    XCTAssertFalse(recorder.snapshot().contains { $0.connectionID == queued.connectionID })

                    await held.finish(manager: manager)
                    heldEdit = nil
                    MCPToolExecutionTracer.setTestSink(nil)
                    await Self.cleanupEndpoint(queued, manager: manager)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await heldEdit?.finish(manager: manager)
                    MCPToolExecutionTracer.setTestSink(nil)
                    if let queuedEndpoint {
                        await Self.cleanupEndpoint(queuedEndpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// A call that names only a window is for the tab that its connection was bound to when it arrived. For a fork, that
        /// also holds if the window is named with `window_id` or not at all. When that binding goes away or changes before the
        /// tool uses the tab, the call is refused and names the tab, and no other tab stands in for it.
        func testACallIsRefusedWhenItsBoundTabChangesBeforeItsToolUsesIt() async throws {
            let provider = ContextBuilderRoutedReplyProvider(reply: "Discovery ran.")
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                let server = context.window.mcpServer
                let manager = context.window.workspaceManager
                let windowID = context.window.windowID
                let connectionID = endpoint.connectionID
                let domainHost = AppDomainRuntimeComposition.shared.runtime.domainHost
                let boundTabID = UUID()
                let otherTabID = UUID()
                var askedTabs: [UUID?] = []

                @MainActor
                func restore() async {
                    await domainHost.debugSetBeforeProviderActivationForTesting(nil)
                    server.setOracleChatSendOverrideForTesting(nil)
                    _ = await server.setWindowToolsEnabled(false)
                }

                do {
                    try Self.appendBackgroundTab(boundTabID, to: context)
                    try Self.appendBackgroundTab(otherTabID, to: context)
                    let toolsEnabled = await server.setWindowToolsEnabled(true)
                    XCTAssertTrue(toolsEnabled)
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                    Self.prepareSyntheticContextBuilderRun(context, receipts: ContextBuilderCommitReceipts())
                    server.setOracleChatSendOverrideForTesting { _, _, tabContext, _ in
                        askedTabs.append(tabContext?.tabID)
                        return ["chat_id": .string("bound-tab"), "response": .string("ok")]
                    }
                    let tabCount = manager.workspace(withID: context.workspaceID)?.composeTabs.count
                    let windowCalls: [(tool: String, arguments: [String: Any])] = [
                        (MCPWindowToolName.prompt, ["op": "set", "text": "Changed"]),
                        (MCPWindowToolName.oracleSend, ["message": "Ask", "new_chat": true]),
                        (MCPWindowToolName.manageSelection, ["op": "add", "paths": [context.fileURL.path]]),
                        (MCPWindowToolName.readFile, ["path": context.fileURL.path]),
                        (MCPWindowToolName.git, ["op": "status"]),
                        (MCPWindowToolName.manageWorktree, ["op": "list"]),
                        (MCPWindowToolName.manageWorktree, ["op": "status", "operation_id": "none", "session_id": UUID().uuidString]),
                        (MCPWindowToolName.manageWorktree, ["op": "unbind", "all": true, "session_id": UUID().uuidString]),
                        (MCPWindowToolName.oracleUtils, ["op": "sessions", "scope": "tab"]),
                        (MCPWindowToolName.contextBuilder, ["instructions": "Check this."])
                    ]
                    let fork: [String: Any] = ["action": "create_tab", "mode": "fork", "bind": false]
                    var calls = windowCalls.map { (tool: $0.tool, arguments: $0.arguments.merging(["_windowID": windowID]) { $1 }) }
                    for window in [["_windowID": windowID], ["window_id": windowID], [:]] {
                        calls.append((MCPGlobalToolName.manageWorkspaces, fork.merging(window) { $1 }))
                    }
                    for rebinds in [true, false] {
                        for (tool, arguments) in calls {
                            let label = "\(tool) \(arguments), \(rebinds ? "bound to another tab" : "binding gone")"
                            try await Self.bindTab(boundTabID, endpoint: endpoint, context: context)
                            await domainHost.debugSetBeforeProviderActivationForTesting { hookedConnectionID, hookedTool, _ in
                                guard hookedConnectionID == connectionID, hookedTool == tool else { return }
                                await MainActor.run {
                                    guard rebinds else {
                                        return server.removeTabContext(forConnectionID: connectionID, clientName: nil, windowID: windowID)
                                    }
                                    try? server.bindTabForConnection(
                                        connectionID: connectionID, clientName: nil, tabID: otherTabID,
                                        workspaceID: context.workspaceID, windowID: windowID
                                    )
                                }
                            }
                            let response = try await endpoint.callTool(
                                name: tool, arguments: arguments, timeoutSeconds: 30
                            )
                            await domainHost.debugSetBeforeProviderActivationForTesting(nil)
                            let text = try Self.toolResultText(response)
                            XCTAssertTrue(text.contains("Retryable bound_tab_changed"), "\(label): \(text)")
                            XCTAssertTrue(
                                text.contains(#"bind_context with {"op":"bind","context_id":"\#(boundTabID.uuidString)"}"#), "\(label): \(text)"
                            )
                        }
                    }
                    XCTAssertEqual(askedTabs, [])
                    XCTAssertEqual(provider.userMessages, [])
                    XCTAssertEqual(manager.workspace(withID: context.workspaceID)?.composeTabs.count, tabCount)
                    for tabID in [boundTabID, otherTabID] {
                        XCTAssertEqual(manager.composeTab(with: tabID)?.promptText, "")
                        XCTAssertEqual(manager.composeTab(with: tabID)?.selection.selectedPaths, [])
                    }

                    // The same calls use the bound tab while it stays bound.
                    try await Self.bindTab(boundTabID, endpoint: endpoint, context: context)
                    for (tool, arguments) in calls.prefix(2) {
                        let response = try await endpoint.callTool(name: tool, arguments: arguments)
                        XCTAssertFalse(response.rawJSON.contains("\"isError\":true"), "\(tool): \(response.rawJSON)")
                    }
                    XCTAssertEqual(manager.composeTab(with: boundTabID)?.promptText, "Changed")
                    XCTAssertEqual(askedTabs, [boundTabID])

                    // The chats listed for a tab are its own, and a new file is selected there. The shown tab isn't used.
                    let shownSelection = manager.composeTab(with: context.tabID)?.selection
                    let listed = try await endpoint.callTool(
                        name: MCPWindowToolName.oracleUtils,
                        arguments: ["op": "sessions", "scope": "tab", "_windowID": windowID, "_rawJSON": true]
                    )
                    XCTAssertEqual(try Self.toolResultObject(listed)["context_id"] as? String, boundTabID.uuidString, listed.rawJSON)
                    let file = context.rootURL.appendingPathComponent("Created.swift")
                    let created = try await endpoint.callTool(
                        name: MCPWindowToolName.applyEdits,
                        arguments: ["path": file.path, "rewrite": "let created = true\n", "on_missing": "create", "_windowID": windowID]
                    )
                    XCTAssertEqual(try? String(contentsOf: file, encoding: .utf8), "let created = true\n", created.rawJSON)
                    XCTAssertEqual(manager.composeTab(with: boundTabID)?.selection.selectedPaths, [file.path], created.rawJSON)
                    XCTAssertEqual(manager.composeTab(with: context.tabID)?.selection, shownSelection)
                    await restore()
                } catch {
                    await restore()
                    throw error
                }
            }
        }

        /// A new file joins whatever its tab has selected by then, under the path that it was written to. A path that only ends
        /// like an existing file's doesn't select that file. An overwritten file keeps the lines of it that are selected. If the
        /// tab is closed by then, the file is still written, and the answer says that it couldn't be selected.
        func testACreatedFileJoinsTheNewestSelectionOfItsTab() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let root = context.rootURL
                let tabID = UUID()
                try Self.appendBackgroundTab(tabID, to: context)
                let toolsEnabled = await context.window.mcpServer.setWindowToolsEnabled(true)
                XCTAssertTrue(toolsEnabled)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                try await Self.bindTab(tabID, endpoint: endpoint, context: context)
                defer { MCPToolExecutionHandlerPhaseContext.setTestSink(nil) }
                let existing = root.appendingPathComponent("Sources/Leaf/New.swift").path
                _ = try await endpoint.callTool(
                    name: MCPWindowToolName.fileActions, arguments: ["action": "create", "path": existing, "content": "let old = true\n"]
                )
                let shownSelection = manager.composeTab(with: context.tabID)?.selection

                @MainActor
                func select(_ paths: [String], slices: [String: [LineRange]] = [:]) {
                    guard var tab = manager.composeTab(with: tabID) else { return }
                    tab.selection = StoredSelection(selectedPaths: paths, slices: slices)
                    manager.updateComposeTabStoredOnly(tab)
                }
                func afterWrite(at phase: MCPToolExecutionHandlerPhase, _ change: @escaping @MainActor @Sendable () -> Void) {
                    MCPToolExecutionHandlerPhaseContext.setTestSink { snapshot in
                        guard snapshot.phase == phase, snapshot.transition == .started else { return }
                        MCPToolExecutionHandlerPhaseContext.setTestSink(nil)
                        let changeOnMain: @Sendable () -> Void = { MainActor.assumeIsolated { change() } }
                        Thread.isMainThread ? changeOnMain() : DispatchQueue.main.sync(execute: changeOnMain)
                    }
                }
                func files() -> Set<String> {
                    let paths = FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? []
                    return Set(paths.filter { $0.hasSuffix("New.swift") }.map { root.appendingPathComponent($0).path })
                }
                let calls: [(tool: String, phase: MCPToolExecutionHandlerPhase, arguments: [String: Any])] = [
                    (
                        MCPWindowToolName.applyEdits, .applyEditsPostWriteFreshness,
                        ["path": "Blue/Sources/Leaf/New.swift", "rewrite": "let new = true\n", "on_missing": "create"]
                    ),
                    (
                        MCPWindowToolName.fileActions, .fileActionsPostMutationSelection,
                        ["action": "create", "path": "Green/Sources/Leaf/New.swift", "content": "let new = true\n"]
                    )
                ]
                for (tool, phase, arguments) in calls {
                    select([context.fileURL.path])
                    let before = files()
                    afterWrite(at: phase) { select([context.fileURL.path, "/also/selected.swift"]) }
                    let response = try await endpoint.callTool(name: tool, arguments: arguments)
                    let created = files().subtracting(before)
                    XCTAssertEqual(created.count, 1, "\(tool): \(response.rawJSON)")
                    XCTAssertEqual(
                        manager.composeTab(with: tabID)?.selection.selectedPaths,
                        [context.fileURL.path, "/also/selected.swift"] + created, "\(tool): \(response.rawJSON)"
                    )
                    XCTAssertFalse(try Self.toolResultText(response).contains("could not be selected"), response.rawJSON)
                }

                let lines = root.appendingPathComponent("Lines.txt")
                func overwrite(lastLine: String) async throws -> PersistentMCPTestRPCResponse {
                    try await endpoint.callTool(name: MCPWindowToolName.fileActions, arguments: [
                        "action": "create", "path": lines.path, "content": "one\ntwo\nthree\nfour\n\(lastLine)\n", "if_exists": "overwrite"
                    ])
                }
                _ = try await overwrite(lastLine: "five")
                for (lastLine, slices) in [("six", [lines.path: [LineRange(start: 2, end: 3)]]), ("seven", [:])] {
                    select([context.fileURL.path] + slices.keys, slices: slices)
                    let response = try await overwrite(lastLine: lastLine)
                    XCTAssertEqual(try String(contentsOf: lines, encoding: .utf8), "one\ntwo\nthree\nfour\n\(lastLine)\n", response.rawJSON)
                    XCTAssertEqual(
                        manager.composeTab(with: tabID)?.selection,
                        StoredSelection(selectedPaths: [context.fileURL.path, lines.path], slices: slices), "\(lastLine): \(response.rawJSON)"
                    )
                }

                let last = root.appendingPathComponent("Last.swift")
                afterWrite(at: .applyEditsPostWriteFreshness) {
                    for index in manager.workspaces.indices {
                        manager.workspaces[index].composeTabs.removeAll { $0.id == tabID }
                    }
                }
                let response = try await endpoint.callTool(
                    name: MCPWindowToolName.applyEdits, arguments: ["path": last.path, "rewrite": "let last = true\n", "on_missing": "create"]
                )
                XCTAssertNil(manager.composeTab(with: tabID))
                XCTAssertTrue(FileManager.default.fileExists(atPath: last.path), response.rawJSON)
                XCTAssertTrue(try Self.toolResultText(response).contains("could not be selected"), response.rawJSON)
                XCTAssertEqual(manager.composeTab(with: context.tabID)?.selection, shownSelection)
            }
        }

        /// A diff is generated for one tab, so a fork of that tab doesn't copy it, and the answer says so.
        func testAForkLeavesOutTheGeneratedDiffsOfItsSource() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let manager = context.window.workspaceManager
                let sourceID = UUID()
                try Self.appendBackgroundTab(sourceID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                let workspace = try XCTUnwrap(manager.workspace(withID: context.workspaceID))
                let diff = manager.gitDataDirectory(for: workspace).appendingPathComponent("repo/all.diff").path
                let file = context.fileURL.path
                for diffs in [[diff], []] {
                    var source = try XCTUnwrap(manager.composeTab(with: sourceID))
                    source.selection = StoredSelection(
                        selectedPaths: [file] + diffs, slices: Dictionary(uniqueKeysWithValues: diffs.map { ($0, []) })
                    )
                    manager.updateComposeTabStoredOnly(source)
                    let known = Set(manager.workspace(withID: context.workspaceID)?.composeTabs.map(\.id) ?? [])
                    let response = try await endpoint.callTool(
                        name: MCPGlobalToolName.manageWorkspaces,
                        arguments: [
                            "action": "create_tab", "mode": "fork", "source_tab": sourceID.uuidString, "bind": false,
                            "window_id": context.window.windowID, "_rawJSON": diffs.isEmpty
                        ]
                    )
                    let fork = try XCTUnwrap(
                        manager.workspace(withID: context.workspaceID)?.composeTabs.first { !known.contains($0.id) }, response.rawJSON
                    )
                    XCTAssertEqual(fork.selection, StoredSelection(selectedPaths: [file]))
                    XCTAssertEqual(manager.composeTab(with: sourceID)?.selection, source.selection)
                    let text = try Self.toolResultText(response)
                    XCTAssertTrue(text.contains("the source tab's generated diffs"), text)
                    XCTAssertEqual(text.contains("\"not_copied\""), diffs.isEmpty, text)
                }
            }
        }

        /// The files of a diff are deleted with the tab that they belong to, so that has to be the tab the diff was made for. A call
        /// whose tab nothing has kept stays with the tab that it finds first, or with none.
        func testTheFilesOfADiffBelongToTheTabItWasMadeFor() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let server = context.window.mcpServer
                let manager = context.window.workspaceManager
                let namedTabID = UUID()
                let laterTabID = UUID()
                try Self.appendBackgroundTab(namedTabID, to: context)
                try Self.appendBackgroundTab(laterTabID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                let git = try ReviewGitRepositoryFixture()
                try git.initializeRepository(at: context.rootURL)
                try git.runGit(["add", "-A"], at: context.rootURL)
                try git.commit("Initial commit", at: context.rootURL)
                try git.write("let changed = true\n", to: context.fileURL.lastPathComponent, at: context.rootURL)

                let response = try await endpoint.callTool(
                    name: MCPWindowToolName.git,
                    arguments: ["op": "diff", "artifacts": true, "context_id": namedTabID.uuidString],
                    timeoutSeconds: 30
                )
                let workspace = try XCTUnwrap(manager.workspace(withID: context.workspaceID))
                let directory = manager.workspaceDirectory(for: workspace)
                let store = GitDiffSnapshotStore()
                func diffTabs() throws -> Set<UUID?> {
                    try Set(store.listRepoKeys(workspaceDirectory: directory).flatMap {
                        try store.listSnapshotEntries(workspaceDirectory: directory, repoKey: $0).map(\.manifest.tabID)
                    })
                }
                XCTAssertEqual(try diffTabs(), [namedTabID], response.rawJSON)

                // The window shows a tab, or that tab is closed. The connection is bound to another one before the diff is selected.
                let bindsFirst = MCPDomainReadSideEffectEmitter { _, _, _, _, operation in
                    try await MainActor.run {
                        try server.bindTabForConnection(
                            connectionID: endpoint.connectionID, clientName: nil, tabID: laterTabID,
                            workspaceID: context.workspaceID, windowID: context.window.windowID
                        )
                    }
                    try await operation()
                }
                for (number, shownTabID) in [context.tabID, UUID()].enumerated() {
                    try git.write("let changed = \(number)\n", to: context.fileURL.lastPathComponent, at: context.rootURL)
                    let hint = MCPServerViewModel.TabContextHint(
                        tabID: shownTabID, workspaceID: context.workspaceID, windowID: context.window.windowID, isFromWindowRoute: true
                    )
                    try await ServerNetworkManager.$currentConnectionID.withValue(endpoint.connectionID) {
                        try await ServerNetworkManager.$currentTabContextHint.withValue(hint) {
                            _ = try await server.gitToolProvider.executeDomainRead(
                                context: .init(handle: nil, connectionID: endpoint.connectionID), appContext: nil,
                                args: ["op": .string("diff"), "artifacts": .bool(true)], sideEffects: bindsFirst
                            )
                        }
                    }
                    XCTAssertEqual(try diffTabs(), number == 0 ? [namedTabID, context.tabID] : [namedTabID, context.tabID, nil])
                    XCTAssertEqual(manager.composeTab(with: laterTabID)?.selection.selectedPaths, [], "shown tab \(number)")
                    server.removeTabContext(forConnectionID: endpoint.connectionID, clientName: nil, windowID: context.window.windowID)
                }
            }
        }

        /// A read adds its file to the selection of the tab it was for. When its connection moves to another tab
        /// meanwhile, the read still answers, and neither tab's selection changes.
        func testAReadSelectsItsFileOnlyInTheTabItWasFor() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let server = context.window.mcpServer
                let manager = context.window.workspaceManager
                let readTabID = UUID()
                let otherTabID = UUID()
                try Self.appendBackgroundTab(readTabID, to: context)
                try Self.appendBackgroundTab(otherTabID, to: context)
                try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint, bindTab: false)
                defer { MCPToolExecutionHandlerPhaseContext.setTestSink(nil) }

                for moves in [true, false] {
                    try await Self.bindTab(readTabID, endpoint: endpoint, context: context)
                    if moves {
                        MCPToolExecutionHandlerPhaseContext.setTestSink { snapshot in
                            guard snapshot.phase == .readFileAutoSelection, snapshot.transition == .started else { return }
                            MCPToolExecutionHandlerPhaseContext.setTestSink(nil)
                            MainActor.assumeIsolated {
                                try? server.bindTabForConnection(
                                    connectionID: endpoint.connectionID, clientName: nil, tabID: otherTabID,
                                    workspaceID: context.workspaceID, windowID: context.window.windowID
                                )
                            }
                        }
                    }
                    let response = try await endpoint.callTool(
                        name: MCPWindowToolName.readFile, arguments: ["path": context.fileURL.path]
                    )
                    let text = try Self.toolResultText(response)
                    XCTAssertTrue(text.contains(context.sentinel), "moves \(moves): \(text)")
                    XCTAssertEqual(
                        server.tabContextByConnectionID[endpoint.connectionID]?.tabID, moves ? otherTabID : readTabID
                    )
                    XCTAssertEqual(
                        manager.composeTab(with: readTabID)?.selection.selectedPaths, moves ? [] : [context.fileURL.path]
                    )
                    XCTAssertEqual(manager.composeTab(with: otherTabID)?.selection.selectedPaths, [], "moves \(moves)")
                }
            }
        }

        /// A client selects a background tab whose Agent session isn't loaded yet and reads once. The read loads the session,
        /// so it already answers from the session's worktree.
        func testFirstReadAfterSelectingAnInactiveAgentTabSucceeds() async throws {
            try await withLeasedFixture { fixture, endpoint in
                let context = fixture.contextA
                let server = context.window.mcpServer
                let manager = context.window.workspaceManager
                let tabID = UUID()
                let worktreeMarker = "WORKTREE_OF_THE_INACTIVE_TAB"
                let worktreeRoot = fixture.rootURL.appendingPathComponent("first-read-worktree", isDirectory: true)
                let worktreeFile = worktreeRoot.appendingPathComponent("Sources/\(context.fileURL.lastPathComponent)")
                try FileManager.default.createDirectory(
                    at: worktreeFile.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try "\(worktreeMarker)\n".write(to: worktreeFile, atomically: true, encoding: .utf8)
                let binding = Self.worktreeBinding(logicalRoot: context.rootURL, worktreeRoot: worktreeRoot)
                try Self.appendBackgroundTab(tabID, to: context)
                let sessionID = try attachUnhydratedAgentSession(to: tabID, in: context, hydratingTo: [binding])

                @MainActor
                func restore() async {
                    await WorkspaceRootBindingProjectionMaterializer(store: context.window.workspaceFileContextStore)
                        .release(sessionID: sessionID)
                }

                do {
                    // A call has to name a window until its connection has one. This binds the active tab.
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)

                    let selected = try await endpoint.callTool(
                        name: MCPGlobalToolName.manageWorkspaces,
                        arguments: [
                            "action": "select_tab", "tab": tabID.uuidString,
                            "window_id": context.window.windowID, "focus": false
                        ]
                    )
                    XCTAssertFalse(selected.rawJSON.contains("\"isError\":true"), selected.rawJSON)
                    let bound = try XCTUnwrap(server.tabContextByConnectionID[endpoint.connectionID], selected.rawJSON)
                    XCTAssertEqual(bound.tabID, tabID)
                    XCTAssertEqual(bound.worktreeBindingState, .unhydrated)
                    XCTAssertNil(bound.frozenFileToolAuthority)

                    let response = try await endpoint.callTool(
                        name: MCPWindowToolName.readFile, arguments: ["path": context.fileURL.path]
                    )
                    let text = try Self.toolResultText(response)
                    XCTAssertTrue(text.contains(worktreeMarker), text)
                    XCTAssertFalse(text.contains(context.sentinel), text)
                    XCTAssertEqual(server.tabContextByConnectionID[endpoint.connectionID]?.tabID, tabID)
                    XCTAssertEqual(manager.composeTab(with: tabID)?.selection.selectedPaths, [context.fileURL.path])
                    XCTAssertEqual(manager.composeTab(with: context.tabID)?.selection.selectedPaths, [])
                    XCTAssertEqual(manager.activeWorkspace?.activeComposeTabID, context.tabID)
                } catch {
                    await restore()
                    throw error
                }
                await restore()
            }
        }

        func testApplyEditsDeadlineDetachesHeldEditAndRefusesItsLateCommit() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                var heldEdit: HeldEdit?
                var queuedEndpoint: PersistentMCPTestEndpoint?

                do {
                    let held = try await Self.startHeldEdit(fixture)
                    heldEdit = held
                    let queued = try await Self.makeAgentRunEndpoint(fixture, label: "after-detach")
                    queuedEndpoint = queued

                    try await held.clock.advanceSleeper(expected: MCPTimeoutPolicy.applyEditsExecutionDeadline)
                    try await held.clock.waitForSleeper(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)
                    try await held.clock.advanceSleeper(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)
                    let editPayload = try await Self.toolResultObject(held.editTask.value)
                    XCTAssertEqual(editPayload["code"] as? String, "tool_execution_timeout")
                    XCTAssertEqual(editPayload["settlement"] as? String, "detached")
                    XCTAssertEqual(editPayload["mutation_state"] as? String, "not_applied")
                    XCTAssertEqual(editPayload["operation_id"] as? String, held.operationID)
                    XCTAssertEqual(editPayload["retryable"] as? Bool, true)

                    // The detached edit no longer holds the window's exclusive slot.
                    let afterDetach = try await queued.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "get"]
                    )
                    XCTAssertFalse(afterDetach.rawJSON.contains("\"isError\":true"), afterDetach.rawJSON)

                    // Released, the escaped edit finds its commit revoked and writes nothing.
                    await held.commitGate.release()
                    let settled = await Self.waitForJournalStatus(.cancelledBeforeCommit, operationID: held.operationID)
                    XCTAssertTrue(settled)
                    XCTAssertEqual(try String(contentsOf: fixture.contextA.fileURL, encoding: .utf8), held.originalText)

                    await held.finish(manager: manager)
                    heldEdit = nil
                    await Self.cleanupEndpoint(queued, manager: manager)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await heldEdit?.finish(manager: manager)
                    if let queuedEndpoint {
                        await Self.cleanupEndpoint(queuedEndpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// Closing a connection revokes its running edit even when the teardown's cancellation misses the
        /// provider, as it does for an edit the view model hasn't registered yet. The stand-in provider ignores
        /// cancellation and has no settlement lease, so only that revocation stops it from beginning its commit.
        func testClosingAConnectionRevokesItsEditWhenTheCancellationMissesIt() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let gate = MCPExecutionIgnoringCancellationGate()
                let probe = CommitBeginProbe()
                var editTask: Task<PersistentMCPTestRPCResponse, Error>?

                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.applyEdits) {
                        await gate.enterAndWait()
                        guard let arbiter = MCPDomainMutationCommitContext.invocationCommitState else {
                            probe.record(.noArbiter)
                            return .string("no arbiter")
                        }
                        do {
                            try await arbiter.beginIfNeeded {}
                            probe.record(.began)
                        } catch is DomainMutationCommitRevokedError {
                            probe.record(.revoked)
                        }
                        return .string("done")
                    }
                    editTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.applyEdits,
                            arguments: [
                                "path": fixture.contextA.fileURL.path,
                                "rewrite": "late content\n",
                                "_rawJSON": true
                            ]
                        )
                    }
                    try await gate.waitUntilEntered(count: 1)

                    _ = await manager.debugCancelActiveToolsOwnedByConnection(
                        endpoint.connectionID,
                        reason: "connection_closed"
                    )
                    await gate.release()
                    _ = try await editTask?.value
                    XCTAssertEqual(probe.outcome, .revoked)

                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.applyEdits, operation: nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await gate.release()
                    editTask?.cancel()
                    if let editTask {
                        _ = try? await editTask.value
                    }
                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.applyEdits, operation: nil)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testCancelledNotificationRevokesInFlightEditAndRemovesQueuedEdit() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let manager = fixture.networkManager
                let commitGate = MCPExecutionIgnoringCancellationGate()
                let recorder = MCPExecutionTraceRecorder()
                let inFlightOperationID = "edit-cancel-in-flight-\(UUID().uuidString)"
                let queuedOperationID = "edit-cancel-queued-\(UUID().uuidString)"
                let originalText = try String(contentsOf: context.fileURL, encoding: .utf8)
                let rootFileService = await context.window.workspaceFileContextStore
                    .fileSystemServiceForTesting(rootID: context.rootID)
                let fileService = try XCTUnwrap(rootFileService)
                var queuedEndpoint: PersistentMCPTestEndpoint?
                var pendingTasks: [Task<PersistentMCPTestRPCResponse, Error>] = []

                MCPToolExecutionTracer.setTestSink { recorder.append($0) }
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let queued = try await Self.makeAgentRunEndpoint(fixture, label: "queued-edit")
                    queuedEndpoint = queued
                    await fileService.setMutationWillCommitHandlerForTesting { _ in
                        await commitGate.enterAndWait()
                    }
                    let inFlightRequestID = endpoint.client.nextRequestIDForTesting()
                    pendingTasks.append(Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.applyEdits,
                            arguments: [
                                "path": context.fileURL.path,
                                "rewrite": "in-flight content\n",
                                "operation_id": inFlightOperationID
                            ]
                        )
                    })
                    try await commitGate.waitUntilEntered(count: 1)

                    // A second edit waits for the window's exclusive slot; cancel it there.
                    let queuedRequestID = queued.client.nextRequestIDForTesting()
                    pendingTasks.append(Task {
                        try await queued.callTool(
                            name: MCPWindowToolName.applyEdits,
                            arguments: [
                                "path": context.fileURL.path,
                                "rewrite": "queued content\n",
                                "operation_id": queuedOperationID
                            ]
                        )
                    })
                    let queuedWaiting = await Self.waitUntil {
                        await manager.hasInFlightCalls(for: queued.connectionID)
                    }
                    XCTAssertTrue(queuedWaiting)
                    try queued.client.sendNotification(
                        method: "notifications/cancelled",
                        params: ["requestId": queuedRequestID, "reason": "issue-213 validation"]
                    )
                    let queuedLeft = await Self.waitUntil {
                        await !manager.hasInFlightCalls(for: queued.connectionID)
                    }
                    XCTAssertTrue(queuedLeft)

                    // Cancel the in-flight edit while its provider is held before the commit.
                    try endpoint.client.sendNotification(
                        method: "notifications/cancelled",
                        params: ["requestId": inFlightRequestID, "reason": "issue-213 validation"]
                    )
                    let cancellationTraced = await Self.waitUntil {
                        recorder.snapshot().contains {
                            $0.connectionID == endpoint.connectionID
                                && $0.phase == .cancellationRequested
                                && $0.cancellationOrigin == .requestCancellation
                                && $0.mutationState == .notApplied
                        }
                    }
                    XCTAssertTrue(cancellationTraced)

                    await commitGate.release()
                    let settled = await Self.waitForJournalStatus(.cancelledBeforeCommit, operationID: inFlightOperationID)
                    XCTAssertTrue(settled)
                    let journal = try await AppDomainRuntimeComposition.shared.runtime.mutationJournal.snapshot()
                    XCTAssertFalse(journal.recordSnapshots.contains { $0.operationID == queuedOperationID })
                    XCTAssertEqual(try String(contentsOf: context.fileURL, encoding: .utf8), originalText)

                    // Both connections stay usable and the window's exclusive slot is free.
                    let probe = try await endpoint.callTool(name: MCPWindowToolName.prompt, arguments: ["op": "get"])
                    XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)
                    let queuedProbe = try await queued.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "get"]
                    )
                    XCTAssertFalse(queuedProbe.rawJSON.contains("\"isError\":true"), queuedProbe.rawJSON)

                    pendingTasks.forEach { $0.cancel() }
                    await fileService.setMutationWillCommitHandlerForTesting(nil)
                    MCPToolExecutionTracer.setTestSink(nil)
                    await Self.cleanupEndpoint(queued, manager: manager)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    pendingTasks.forEach { $0.cancel() }
                    await commitGate.release()
                    await fileService.setMutationWillCommitHandlerForTesting(nil)
                    MCPToolExecutionTracer.setTestSink(nil)
                    if let queuedEndpoint {
                        await Self.cleanupEndpoint(queuedEndpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testCommittedEditReconcilesAfterDeadlineWithoutEarlyPathRelease() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let manager = fixture.networkManager
                let clock = MCPExportWatchdogManualClock()
                let ioGate = MCPExecutionIgnoringCancellationGate()
                let operationID = "edit-committed-\(UUID().uuidString)"
                let rootFileService = await context.window.workspaceFileContextStore
                    .fileSystemServiceForTesting(rootID: context.rootID)
                let fileService = try XCTUnwrap(rootFileService)
                var editTask: Task<PersistentMCPTestRPCResponse, Error>?

                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    // Hold the dispatched write: the commit has begun and the I/O has not landed.
                    await fileService.setMutationIOWillBeginHandlerForTesting { _ in
                        await ioGate.enterAndWait()
                    }
                    let activeEditTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.applyEdits,
                            arguments: [
                                "path": context.fileURL.path,
                                "rewrite": "committed content\n",
                                "operation_id": operationID,
                                "_rawJSON": true
                            ]
                        )
                    }
                    editTask = activeEditTask
                    try await ioGate.waitUntilEntered(count: 1)
                    try await clock.waitForSleeper(expected: MCPTimeoutPolicy.applyEditsExecutionDeadline)
                    try await clock.advanceSleeper(expected: MCPTimeoutPolicy.applyEditsExecutionDeadline)

                    let payload = try await Self.toolResultObject(activeEditTask.value)
                    editTask = nil
                    XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                    XCTAssertEqual(payload["mutation_state"] as? String, "indeterminate_after_commit")
                    XCTAssertEqual(payload["operation_id"] as? String, operationID)
                    XCTAssertEqual(payload["retryable"] as? Bool, false)

                    // The dispatched write keeps its path: a conflicting edit is refused meanwhile.
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    let conflict = try await endpoint.callTool(
                        name: MCPWindowToolName.applyEdits,
                        arguments: ["path": context.fileURL.path, "rewrite": "conflicting content\n"]
                    )
                    XCTAssertTrue(conflict.rawJSON.contains("\"isError\":true"), conflict.rawJSON)

                    await ioGate.release()
                    let landed = await Self.waitUntil {
                        (try? String(contentsOf: context.fileURL, encoding: .utf8)) == "committed content\n"
                    }
                    XCTAssertTrue(landed)
                    let record = try await Self.journalRecord(operationID: operationID)
                    XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.indeterminateAfterCommit.rawValue)

                    // Once the write reconciles, the path accepts the next edit.
                    await fileService.setMutationIOWillBeginHandlerForTesting(nil)
                    let reconciled = await Self.waitUntil {
                        guard let next = try? await endpoint.callTool(
                            name: MCPWindowToolName.applyEdits,
                            arguments: ["path": context.fileURL.path, "rewrite": "next content\n"]
                        ) else { return false }
                        return !next.rawJSON.contains("\"isError\":true")
                    }
                    XCTAssertTrue(reconciled)
                    XCTAssertEqual(try String(contentsOf: context.fileURL, encoding: .utf8), "next content\n")

                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    editTask?.cancel()
                    await ioGate.release()
                    if let editTask {
                        _ = try? await editTask.value
                    }
                    await fileService.setMutationIOWillBeginHandlerForTesting(nil)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testExpiredClientEnvelopeRejectsBeforeProviderAndJournalForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let operationID = "expired-envelope-\(toolName)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    let phaseProbe = MCPPromptExportPhaseProbe()

                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { _ in
                        await phaseProbe.recordEntry()
                    }
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let response = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": exportURL.path,
                                "operation_id": operationID,
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "expires_at_unix_milliseconds": 0
                                ]
                            ]
                        )
                        let payload = try Self.toolResultObject(response)
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_admission_timeout")
                        XCTAssertEqual(payload["retryable"] as? Bool, true)
                        XCTAssertEqual(payload["mutation_state"] as? String, "not_applied")
                        XCTAssertEqual(payload["operation_id"] as? String, operationID)
                        XCTAssertEqual(payload["tool"] as? String, toolName)
                        XCTAssertEqual(payload["cancellation_origin"] as? String, "client_deadline")
                        XCTAssertEqual(payload["settlement"] as? String, "admission_timeout")
                        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                        let providerEntryCount = await phaseProbe.entryCount()
                        XCTAssertEqual(providerEntryCount, 0)
                        let journal = try await AppDomainRuntimeComposition.shared.runtime.mutationJournal.snapshot()
                        XCTAssertFalse(journal.recordSnapshots.contains { $0.operationID == operationID })

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testInvalidDirectEnvelopeRejectsBeforeProviderAndJournalForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                for invalidCase in ["malformed", "unknown"] {
                    try await MCPSharedServerTestLease.shared.withLease { lease in
                        let fixture = try await PersistentMCPTestFixture.make(
                            lease: lease,
                            domainRuntime: AppDomainRuntimeComposition.shared.runtime
                        )
                        let manager = fixture.networkManager
                        let endpoint = try fixture.endpointA()
                        let operationID = "invalid-envelope-\(invalidCase)-\(toolName)-\(UUID().uuidString)"
                        let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                        let phaseProbe = MCPPromptExportPhaseProbe()
                        let invalidEnvelope: Any = if invalidCase == "malformed" {
                            "malformed"
                        } else {
                            [
                                "kind": "future_prompt_export_v2",
                                "expires_at_unix_milliseconds": 1_800_000_000_123
                            ]
                        }

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { _ in
                            await phaseProbe.recordEntry()
                        }
                        do {
                            try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                            let response = try await endpoint.callTool(
                                name: toolName,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true,
                                    MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: invalidEnvelope
                                ]
                            )
                            let payload = try Self.toolResultObject(response)
                            XCTAssertEqual(payload["code"] as? String, "tool_execution_invalid_envelope")
                            XCTAssertEqual(payload["retryable"] as? Bool, false)
                            XCTAssertEqual(payload["mutation_state"] as? String, "not_applied")
                            XCTAssertEqual(payload["operation_id"] as? String, operationID)
                            XCTAssertEqual(payload["tool"] as? String, toolName)
                            XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                            let providerEntryCount = await phaseProbe.entryCount()
                            XCTAssertEqual(providerEntryCount, 0)
                            let journal = try await AppDomainRuntimeComposition.shared.runtime.mutationJournal.snapshot()
                            XCTAssertFalse(journal.recordSnapshots.contains { $0.operationID == operationID })

                            MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                            await manager.debugSetDomainPeerIdentityForTesting(
                                connectionID: endpoint.connectionID,
                                identity: nil
                            )
                            await fixture.cleanup()
                            try await fixture.assertCleanedUp()
                        } catch {
                            MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                            await manager.debugSetDomainPeerIdentityForTesting(
                                connectionID: endpoint.connectionID,
                                identity: nil
                            )
                            await fixture.cleanup()
                            throw error
                        }
                    }
                }
            }
        }

        func testPromptExportDeadlineRemainsProviderEntryBasedAcrossDelayedWatchdogInstallationForAllTimeoutModes() async throws {
            let timeoutModes: [String?] = [nil, "explicit_finite", "explicit_unbounded"]
            for toolName in ["prompt", "workspace_context"] {
                for timeoutMode in timeoutModes {
                    try await MCPSharedServerTestLease.shared.withLease { lease in
                        let fixture = try await PersistentMCPTestFixture.make(
                            lease: lease,
                            domainRuntime: AppDomainRuntimeComposition.shared.runtime
                        )
                        let manager = fixture.networkManager
                        let endpoint = try fixture.endpointA()
                        let connectionID = endpoint.connectionID
                        let domainHost = AppDomainRuntimeComposition.shared.runtime.domainHost
                        let clock = MCPExportWatchdogManualClock()
                        let hostGate = MCPExecutionIgnoringCancellationGate()
                        let watchdogInstallationGate = MCPExecutionIgnoringCancellationGate()
                        let providerGate = MCPExecutionIgnoringCancellationGate()
                        let recorder = MCPExecutionTraceRecorder()
                        let watchdogInstallationDelay: Duration = .seconds(7)
                        let timeoutModeLabel = timeoutMode ?? "ordinary"
                        let operationID = "provider-entry-origin-\(timeoutModeLabel)-\(toolName)-\(UUID().uuidString)"
                        let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                        var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                        var pendingError: Error?

                        @MainActor
                        func cleanup() async throws {
                            await hostGate.release()
                            await watchdogInstallationGate.release()
                            await providerGate.release()
                            if let responseTask {
                                responseTask.cancel()
                                _ = try? await responseTask.value
                            }
                            await domainHost.debugSetBeforeProviderActivationForTesting(nil)
                            await manager.debugSetAfterPromptExportProviderEntryForTesting(nil)
                            MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                            MCPToolExecutionTracer.setTestSink(nil)
                            await manager.debugSetDomainPeerIdentityForTesting(
                                connectionID: connectionID,
                                identity: nil
                            )
                            await manager.debugResetToolExecutionWatchdogEnvironment()
                            await fixture.cleanup()
                            try await fixture.assertCleanedUp()
                        }

                        do {
                            try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                            await domainHost.debugSetBeforeProviderActivationForTesting {
                                hookedConnectionID,
                                hookedToolName,
                                _ in
                                guard hookedConnectionID == connectionID,
                                      hookedToolName == toolName
                                else { return }
                                await hostGate.enterAndWait()
                            }
                            await manager.debugSetAfterPromptExportProviderEntryForTesting {
                                hookedConnectionID,
                                hookedToolName in
                                guard hookedConnectionID == connectionID,
                                      hookedToolName == toolName
                                else { return }
                                await watchdogInstallationGate.enterAndWait()
                            }
                            MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                                guard phase == .beforeDurableWrite else { return }
                                await providerGate.enterAndWait()
                            }
                            MCPToolExecutionTracer.setTestSink { recorder.append($0) }
                            await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                            var callArguments: [String: Any] = [
                                "op": "export",
                                "path": exportURL.path,
                                "operation_id": operationID,
                                "_rawJSON": true
                            ]
                            if let timeoutMode {
                                callArguments[MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey] = [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "timeout_mode": timeoutMode
                                ]
                            }
                            let activeResponseTask = Task {
                                try await endpoint.callTool(
                                    name: toolName,
                                    arguments: callArguments
                                )
                            }
                            responseTask = activeResponseTask
                            try await hostGate.waitUntilEntered(count: 1)
                            let preEntrySleeperCount = await clock.sleeperCount()
                            XCTAssertEqual(preEntrySleeperCount, 0)

                            try await clock.advanceWithoutSleepers(
                                by: .seconds(MCPTimeoutPolicy.promptExportAdmissionHeadroomSeconds)
                                    - .nanoseconds(1)
                            )
                            await hostGate.release()
                            try await providerGate.waitUntilEntered(count: 1)
                            try await watchdogInstallationGate.waitUntilEntered(count: 1)
                            let preWatchdogSleeperCount = await clock.sleeperCount()
                            XCTAssertEqual(preWatchdogSleeperCount, 0)
                            try await clock.advanceWithoutSleepers(by: watchdogInstallationDelay)
                            await watchdogInstallationGate.release()
                            try await clock.waitForSleeperCount(1)
                            XCTAssertFalse(recorder.snapshot().contains {
                                $0.toolName == toolName && $0.phase == .deadlineExpired
                            })

                            let rebasedDeadlineSleep = MCPTimeoutPolicy.promptExportExecutionDeadline
                                - watchdogInstallationDelay
                            try await clock.advanceWithoutWakingSleepers(
                                by: rebasedDeadlineSleep - .seconds(1)
                            )
                            XCTAssertFalse(recorder.snapshot().contains {
                                $0.toolName == toolName && $0.phase == .deadlineExpired
                            })
                            try await clock.advanceNext(expected: rebasedDeadlineSleep)
                            let deadlineExpired = await Self.waitUntil {
                                recorder.snapshot().contains {
                                    $0.toolName == toolName && $0.phase == .deadlineExpired
                                }
                            }
                            XCTAssertTrue(deadlineExpired)
                            await providerGate.release()

                            let payload = try await Self.toolResultObject(activeResponseTask.value)
                            responseTask = nil
                            XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                            XCTAssertEqual(payload["settlement"] as? String, "cancellation")
                            XCTAssertEqual(payload["mutation_state"] as? String, "not_applied")
                            XCTAssertEqual(payload["retryable"] as? Bool, true)
                            XCTAssertEqual(payload["operation_id"] as? String, operationID)
                            XCTAssertEqual(payload["tool"] as? String, toolName)
                            XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                            let record = try await Self.journalRecord(operationID: operationID)
                            XCTAssertEqual(
                                record.status.rawValue,
                                DomainMutationJournalStatus.cancelledBeforeCommit.rawValue
                            )
                        } catch {
                            pendingError = error
                        }
                        do {
                            try await cleanup()
                        } catch {
                            if pendingError == nil {
                                pendingError = error
                            }
                        }
                        if let pendingError {
                            throw pendingError
                        }
                    }
                }
            }
        }

        func testPromptExportPreDeadlineCompletionWinsAfterDelayedWatchdogInstallationForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await Self.assertPromptExportDelayedWatchdogCompletion(
                    toolName: toolName,
                    completionInstant: MCPTimeoutPolicy.promptExportExecutionDeadline - .nanoseconds(1),
                    expectsTimeout: false
                )
            }
        }

        func testPromptExportPostDeadlineCompletionTimesOutAfterDelayedWatchdogInstallationForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await Self.assertPromptExportDelayedWatchdogCompletion(
                    toolName: toolName,
                    completionInstant: MCPTimeoutPolicy.promptExportExecutionDeadline + .nanoseconds(1),
                    expectsTimeout: true
                )
            }
        }

        func testExplicitTimeoutModesUseAuthoritativeHostCompletionAcrossDelayedObservationForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                for timeoutMode in ["explicit_finite", "explicit_unbounded"] {
                    for expectsTimeout in [false, true] {
                        try await Self.assertPromptExportDelayedWatchdogCompletion(
                            toolName: toolName,
                            timeoutMode: timeoutMode,
                            completionInstant: MCPTimeoutPolicy.promptExportExecutionDeadline
                                + (expectsTimeout ? .nanoseconds(1) : .nanoseconds(-1)),
                            expectsTimeout: expectsTimeout
                        )
                    }
                }
            }
        }

        func testPromptExportCancellationAfterProviderEntryRetainsWatchdogSettlementOwnershipForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let connectionID = endpoint.connectionID
                    let context = fixture.contextA
                    let domainHost = AppDomainRuntimeComposition.shared.runtime.domainHost
                    let clock = MCPExportWatchdogManualClock()
                    let watchdogInstallationGate = MCPExecutionIgnoringCancellationGate()
                    let providerGate = MCPExecutionIgnoringCancellationGate()
                    let cancellationProbe = MCPPromptExportPhaseProbe()
                    let observerProbe = MCPToolEventObserverProbe()
                    let recorder = MCPExecutionTraceRecorder()
                    let operationID = "provider-entry-cancellation-\(toolName)-\(UUID().uuidString)"
                    let exportURL = context.rootURL.appendingPathComponent("\(operationID).md")
                    let runID = UUID()
                    let initialHostActiveInvocationCount = await domainHost.snapshot().activeInvocationCount
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                    var observerToken: UUID?
                    var pendingError: Error?

                    @MainActor
                    func cleanup() async throws {
                        await watchdogInstallationGate.release()
                        await providerGate.release()
                        if let responseTask {
                            responseTask.cancel()
                            _ = try? await responseTask.value
                        }
                        await manager.debugSetAfterPromptExportProviderEntryForTesting(nil)
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        MCPToolExecutionTracer.setTestSink(nil)
                        if let observerToken {
                            await manager.unregisterToolEventObserver(for: runID, token: observerToken)
                        }
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    }

                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        await manager.debugSeedConnectionRunRouting(
                            connectionID: connectionID,
                            runID: runID,
                            windowID: context.window.windowID
                        )
                        observerToken = await manager.registerToolEventObserver(
                            for: runID,
                            observer: ServerNetworkManager.ToolEventObserver(
                                onCalled: { _, observedToolName, _ in
                                    guard observedToolName == toolName else { return }
                                    await observerProbe.recordCalled()
                                },
                                onCompleted: { _, observedToolName, _, _, _ in
                                    guard observedToolName == toolName else { return }
                                    await observerProbe.recordCompleted()
                                }
                            )
                        )
                        await manager.debugSetAfterPromptExportProviderEntryForTesting {
                            hookedConnectionID,
                            hookedToolName in
                            guard hookedConnectionID == connectionID,
                                  hookedToolName == toolName
                            else { return }
                            await watchdogInstallationGate.enterAndWait()
                            // This hook runs inline on the server handler, placing cancellation
                            // after provider entry and before watchdog construction.
                            withUnsafeCurrentTask { $0?.cancel() }
                            await cancellationProbe.recordEntry()
                        }
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                            guard phase == .beforeDurableWrite else { return }
                            await providerGate.enterAndWait()
                        }
                        MCPToolExecutionTracer.setTestSink { recorder.append($0) }
                        await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: toolName,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        try await watchdogInstallationGate.waitUntilEntered(count: 1)
                        try await providerGate.waitUntilEntered(count: 1)
                        let preWatchdogSleeperCount = await clock.sleeperCount()
                        XCTAssertEqual(preWatchdogSleeperCount, 0)

                        await watchdogInstallationGate.release()
                        let cancellationReachedInstallationGap = await Self.waitUntil {
                            await cancellationProbe.entryCount() == 1
                        }
                        XCTAssertTrue(cancellationReachedInstallationGap)

                        let watchdogOwnedCancellation = await Self.waitUntil {
                            recorder.snapshot().contains {
                                $0.connectionID == connectionID
                                    && $0.toolName == toolName
                                    && $0.phase == .cancellationRequested
                                    && $0.cancellationOrigin == .requestCancellation
                            }
                        }
                        XCTAssertTrue(watchdogOwnedCancellation)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                        _ = try? await activeResponseTask.value
                        responseTask = nil
                        let cancellationCompletionCount = await observerProbe.completedCount()
                        XCTAssertEqual(cancellationCompletionCount, 1)

                        await providerGate.release()

                        let hostDrained = await Self.waitUntil {
                            await domainHost.snapshot().activeInvocationCount == initialHostActiveInvocationCount
                        }
                        XCTAssertTrue(hostDrained)
                        let settlementPublished = await Self.waitUntil {
                            recorder.snapshot().contains {
                                $0.connectionID == connectionID
                                    && $0.toolName == toolName
                                    && $0.phase == .handlerCompleted
                                    && $0.cancellationOrigin == .requestCancellation
                                    && $0.cancellationOutcome == MCPToolExecutionSettlement.cancellation.rawValue
                            }
                        }
                        XCTAssertTrue(settlementPublished)
                        let completionPublished = await Self.waitUntil {
                            await observerProbe.completedCount() == 1
                        }
                        XCTAssertTrue(completionPublished)
                        let calledCount = await observerProbe.calledCount()
                        let completedCount = await observerProbe.completedCount()
                        XCTAssertEqual(calledCount, 1)
                        XCTAssertEqual(completedCount, 1)
                        let requestCancellationEvents = recorder.snapshot().count {
                            $0.connectionID == connectionID
                                && $0.toolName == toolName
                                && $0.phase == .cancellationRequested
                                && $0.cancellationOrigin == .requestCancellation
                        }
                        let settlementEvents = recorder.snapshot().count {
                            $0.connectionID == connectionID
                                && $0.toolName == toolName
                                && $0.phase == .handlerCompleted
                                && $0.cancellationOrigin == .requestCancellation
                        }
                        XCTAssertEqual(requestCancellationEvents, 1)
                        XCTAssertEqual(settlementEvents, 1)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(
                            record.status.rawValue,
                            DomainMutationJournalStatus.cancelledBeforeCommit.rawValue
                        )
                        let sleepersDrained = await Self.waitUntil {
                            await clock.sleeperCount() == 0
                        }
                        XCTAssertTrue(sleepersDrained)
                    } catch {
                        pendingError = error
                    }
                    do {
                        try await cleanup()
                    } catch {
                        if pendingError == nil {
                            pendingError = error
                        }
                    }
                    if let pendingError {
                        throw pendingError
                    }
                }
            }
        }

        func testPromptExportDeadlineEqualityPreservesAppliedAuthorityForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                let operationID = "applied-equality-\(toolName)-\(UUID().uuidString)"
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let clock = MCPExportWatchdogManualClock()
                    let preWriteGate = MCPExecutionIgnoringCancellationGate()
                    let schedulingGate = ExecutionWatchdogSchedulingGate(blocking: .operationCompleted)
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(toolName)-\(operationID).md")
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment(
                        eventDidProduce: { await schedulingGate.eventDidProduce($0) },
                        beforeEventConsumption: { await schedulingGate.beforeEventConsumption($0) }
                    ))
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .beforeDurableWrite else { return }
                        await preWriteGate.enterAndWait()
                    }
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: toolName,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        try await clock.waitForSleeperCount(1)
                        try await preWriteGate.waitUntilEntered(count: 1)
                        try await clock.advanceWithoutWakingSleepers(
                            by: MCPTimeoutPolicy.promptExportExecutionDeadline
                        )
                        await preWriteGate.release()
                        await schedulingGate.waitUntilConsumptionPaused()
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.promptExportExecutionDeadline)
                        await schedulingGate.waitUntilProduced(.deadlineExpired)
                        await schedulingGate.open()

                        let response = try await activeResponseTask.value
                        let payload = try Self.toolResultObject(response)
                        responseTask = nil
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                        XCTAssertEqual(payload["settlement"] as? String, "success")
                        XCTAssertEqual(payload["mutation_state"] as? String, "applied")
                        XCTAssertEqual(payload["retryable"] as? Bool, false)
                        XCTAssertEqual(payload["operation_id"] as? String, operationID)
                        XCTAssertEqual(payload["tool"] as? String, toolName)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(record.toolName, toolName)
                        XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.applied.rawValue)

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        await preWriteGate.release()
                        await schedulingGate.open()
                        responseTask?.cancel()
                        if let responseTask {
                            _ = try? await responseTask.value
                        }
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testPromptExportWatchdogPreservesPreAndPostCommitTruth() async throws {
            for (toolName, postCommit) in ["prompt", "workspace_context"].flatMap({ toolName in
                [false, true].map { (toolName, $0) }
            }) {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let clock = MCPExportWatchdogManualClock()
                    let phaseGate = MCPExecutionIgnoringCancellationGate()
                    let label = "\(toolName)-\(postCommit ? "post-commit" : "pre-commit")"
                    let operationID = "\(label)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == (postCommit ? .afterDurableWrite : .beforeDurableWrite) else { return }
                        await phaseGate.enterAndWait()
                    }
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: toolName,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        try await clock.waitForSleeperCount(1)
                        try await phaseGate.waitUntilEntered(count: 1)
                        XCTAssertEqual(FileManager.default.fileExists(atPath: exportURL.path), postCommit)
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.promptExportExecutionDeadline)
                        await phaseGate.release()

                        let response = try await activeResponseTask.value
                        let payload = try Self.toolResultObject(response)
                        responseTask = nil
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                        XCTAssertEqual(payload["settlement"] as? String, postCommit ? "error" : "cancellation")
                        XCTAssertEqual(
                            payload["mutation_state"] as? String,
                            postCommit ? "indeterminate_after_commit" : "not_applied"
                        )
                        XCTAssertEqual(payload["retryable"] as? Bool, !postCommit)
                        XCTAssertEqual(payload["operation_id"] as? String, operationID)
                        XCTAssertEqual(payload["tool"] as? String, toolName)
                        XCTAssertEqual(FileManager.default.fileExists(atPath: exportURL.path), postCommit)
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(
                            record.status.rawValue,
                            postCommit
                                ? DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                                : DomainMutationJournalStatus.cancelledBeforeCommit.rawValue
                        )

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        await phaseGate.release()
                        responseTask?.cancel()
                        if let responseTask {
                            _ = try? await responseTask.value
                        }
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testPromptExportCleanupUnresponsiveRetainsEventualJournalTruth() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let clock = MCPExportWatchdogManualClock()
                    let afterWriteGate = MCPExecutionIgnoringCancellationGate()
                    let operationID = "cleanup-unresponsive-\(toolName)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .afterDurableWrite else { return }
                        await afterWriteGate.enterAndWait()
                    }
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: toolName,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        try await clock.waitForSleeperCount(1)
                        try await afterWriteGate.waitUntilEntered(count: 1)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.promptExportExecutionDeadline)
                        try await clock.waitForSleeperCount(1)
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)
                        let terminalResponse = try await activeResponseTask.value
                        responseTask = nil
                        let terminalError = try Self.watchdogTerminalError(from: terminalResponse)
                        XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                        let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                        XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                        XCTAssertEqual(terminalData["tool_name"] as? String, toolName)
                        XCTAssertFalse((terminalData["handler_phase"] as? String ?? "").isEmpty)
                        XCTAssertNotNil((terminalData["invocation_id"] as? String).flatMap(UUID.init(uuidString:)))
                        let isTerminal = await manager.debugIsExecutionWatchdogTerminal(
                            connectionID: endpoint.connectionID
                        )
                        XCTAssertTrue(isTerminal)

                        await afterWriteGate.release()
                        let settled = await Self.waitUntil {
                            guard let record = try? await Self.journalRecord(operationID: operationID) else { return false }
                            return record.status.rawValue == DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                        }
                        XCTAssertTrue(settled)
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(
                            record.status.rawValue,
                            DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                        )
                        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                    } catch {
                        await afterWriteGate.release()
                        responseTask?.cancel()
                        if let responseTask {
                            _ = try? await responseTask.value
                        }
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testWatchdogForceDisconnectWritesTerminalJSONRPCErrorsForEveryPipelinedRequest() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let endpoint = try fixture.endpointA()
                let clock = MCPExportWatchdogManualClock()
                let providerGate = MCPExecutionIgnoringCancellationGate()
                var firstTask: Task<PersistentMCPTestRPCResponse, Error>?
                var secondTask: Task<PersistentMCPTestRPCResponse, Error>?

                await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.prompt) {
                    await providerGate.enterAndWait()
                    return .object(["ok": .bool(true)])
                }
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let firstRequestID = endpoint.client.nextRequestIDForTesting()
                    let activeFirstTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: ["op": "export", "_rawJSON": true]
                        )
                    }
                    firstTask = activeFirstTask
                    try await providerGate.waitUntilEntered(count: 1)
                    try await clock.waitForSleeper(
                        expected: MCPTimeoutPolicy.promptExportExecutionDeadline
                    )
                    let initialIngress = await endpoint.connectionManager.transportIngressSnapshot()
                    let initialAcceptedFrameCount = try XCTUnwrap(initialIngress?.acceptedFrameCount)

                    let secondRequestID = endpoint.client.nextRequestIDForTesting()
                    let activeSecondTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: ["op": "export", "_rawJSON": true]
                        )
                    }
                    secondTask = activeSecondTask
                    let secondFrameAccepted = await Self.waitUntil {
                        guard let ingress = await endpoint.connectionManager.transportIngressSnapshot() else {
                            return false
                        }
                        return ingress.acceptedFrameCount >= initialAcceptedFrameCount + 1
                    }
                    XCTAssertTrue(secondFrameAccepted)

                    try await clock.advanceNext(expected: MCPTimeoutPolicy.promptExportExecutionDeadline)
                    try await clock.waitForSleeper(
                        expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace
                    )
                    try await clock.advanceSleeper(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)

                    let firstResponse = try await activeFirstTask.value
                    firstTask = nil
                    let secondResponse = try await activeSecondTask.value
                    secondTask = nil
                    XCTAssertEqual(
                        Set([firstResponse.id, secondResponse.id]),
                        Set([firstRequestID, secondRequestID])
                    )
                    for response in [firstResponse, secondResponse] {
                        let terminalError = try Self.watchdogTerminalError(from: response)
                        XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                        let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                        XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                        XCTAssertEqual(terminalData["tool_name"] as? String, MCPWindowToolName.prompt)
                        XCTAssertFalse((terminalData["handler_phase"] as? String ?? "").isEmpty)
                        XCTAssertNotNil((terminalData["invocation_id"] as? String).flatMap(UUID.init(uuidString:)))
                    }
                    let isTerminal = await manager.debugIsExecutionWatchdogTerminal(
                        connectionID: endpoint.connectionID
                    )
                    XCTAssertTrue(isTerminal)

                    do {
                        _ = try await endpoint.client.request(method: "tools/list", params: [:])
                        XCTFail("watchdog-terminal socket unexpectedly accepted a request")
                    } catch PersistentMCPTestSocketClient.ClientError.closed {
                        // The two terminal errors were delivered before the connection closed.
                    } catch let PersistentMCPTestSocketClient.ClientError.posix(_, code)
                        where code == EPIPE || code == ECONNRESET
                    {
                        // The server can finish closing before the reader sees EOF.
                    }

                    await providerGate.release()
                    await manager.debugSetResolvedToolOperationOverride(
                        toolName: MCPWindowToolName.prompt,
                        operation: nil
                    )
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await providerGate.release()
                    firstTask?.cancel()
                    secondTask?.cancel()
                    if let firstTask {
                        _ = try? await firstTask.value
                    }
                    if let secondTask {
                        _ = try? await secondTask.value
                    }
                    await manager.debugSetResolvedToolOperationOverride(
                        toolName: MCPWindowToolName.prompt,
                        operation: nil
                    )
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testRealManageSelectionDrainTimeoutSettlesDuringGraceAndKeepsQueuedCallUsable() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease)
                let clock = MCPExportWatchdogManualClock()
                let gate = MCPExecutionIgnoringCancellationGate()
                let recorder = MCPExecutionTraceRecorder()
                let manager = fixture.networkManager
                let server = fixture.contextA.window.mcpServer
                var endpoint: PersistentMCPTestEndpoint?
                var manageTask: Task<PersistentMCPTestRPCResponse, Error>?
                var queuedReadTask: Task<PersistentMCPTestRPCResponse, Error>?

                MCPToolExecutionTracer.setTestSink { recorder.append($0) }
                server.setReadFileAutoSelectionCanonicalApplyGateForTesting {
                    await gate.enterAndWait()
                }
                do {
                    let clientName = "real-manage-selection-watchdog-\(UUID().uuidString)"
                    await manager.installClientConnectionPolicy(
                        for: clientName,
                        windowID: fixture.contextA.window.windowID,
                        restrictedTools: [],
                        tabID: fixture.contextA.tabID,
                        runID: UUID(),
                        additionalTools: [],
                        purpose: .agentModeRun
                    )
                    let createdEndpoint = try await PersistentMCPTestEndpoint.make(
                        label: "real-manage-selection-watchdog",
                        networkManager: manager,
                        clientName: clientName,
                        requiredToolNames: [
                            MCPWindowToolName.readFile,
                            MCPWindowToolName.manageSelection
                        ]
                    )
                    endpoint = createdEndpoint
                    try await Self.activateWorkspace(for: fixture.contextA)
                    let readTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": fixture.contextA.fileURL.path]
                        )
                    }
                    try await gate.waitUntilEntered(count: 1)
                    _ = try await readTask.value

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    let activeManageTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.manageSelection,
                            arguments: ["op": "get"]
                        )
                    }
                    manageTask = activeManageTask
                    try await clock.waitForSleeperCount(1)
                    let waiterRegistered = await Self.waitUntil {
                        server.readFileAutoSelectionDiagnosticsSnapshot().canonicalWaiterCount == 1
                    }
                    XCTAssertTrue(waiterRegistered)

                    let activeQueuedReadTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": fixture.contextA.fileURL.path]
                        )
                    }
                    queuedReadTask = activeQueuedReadTask
                    let queuedReadResponse = try await activeQueuedReadTask.value
                    queuedReadTask = nil
                    let queuedReadText = try Self.toolResultText(queuedReadResponse)
                    XCTAssertTrue(queuedReadText.contains(fixture.contextA.sentinel), queuedReadText)

                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolExecutionDeadline)
                    let timeoutResponse = try await activeManageTask.value
                    manageTask = nil
                    let timeoutText = try Self.toolResultText(timeoutResponse)
                    XCTAssertEqual(timeoutText.components(separatedBy: "tool_execution_timeout").count - 1, 1, timeoutText)
                    XCTAssertEqual(server.readFileAutoSelectionDiagnosticsSnapshot().canonicalWaiterCount, 0)
                    XCTAssertEqual(server.readFileAutoSelectionDiagnosticsSnapshot().canonicalWorkerCount, 1)

                    let isTerminal = await manager.debugIsExecutionWatchdogTerminal(connectionID: createdEndpoint.connectionID)
                    XCTAssertFalse(isTerminal)
                    let events = recorder.snapshot().filter {
                        $0.connectionID == createdEndpoint.connectionID
                            && $0.toolName == MCPWindowToolName.manageSelection
                    }
                    XCTAssertTrue(events.contains { $0.phase == .deadlineExpired })
                    XCTAssertFalse(events.contains { $0.phase == .cleanupGraceExpired })
                    XCTAssertFalse(events.contains { $0.phase == .connectionForceDisconnectRequested })

                    await gate.release()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    _ = try await createdEndpoint.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "get"]
                    )
                    _ = try await createdEndpoint.client.request(method: "tools/list", params: [:])

                    MCPToolExecutionTracer.setTestSink(nil)
                    await Self.cleanupEndpoint(createdEndpoint, manager: manager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    manageTask?.cancel()
                    queuedReadTask?.cancel()
                    await gate.release()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    MCPToolExecutionTracer.setTestSink(nil)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    if let manageTask {
                        _ = try? await manageTask.value
                    }
                    if let queuedReadTask {
                        _ = try? await queuedReadTask.value
                    }
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testReadAutoSelectionThenImmediateManageSelectionAddAndGetPreservesCanonicalOwnership() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease)
                let gate = MCPExecutionIgnoringCancellationGate()
                let server = fixture.contextA.window.mcpServer
                let store = fixture.contextA.window.workspaceFileContextStore
                let manager = fixture.networkManager
                let secondRelativePath = "Sources/ImmediateOwnership.swift"
                let secondURL = fixture.contextA.rootURL.appendingPathComponent(secondRelativePath)
                var endpoint: PersistentMCPTestEndpoint?
                _ = try await store.createFile(
                    rootID: fixture.contextA.rootID,
                    relativePath: secondRelativePath,
                    content: SwiftFixtureSource.emptyStruct("ImmediateOwnership")
                )
                server.setReadFileAutoSelectionCanonicalApplyGateForTesting {
                    await gate.enterAndWait()
                }
                do {
                    let clientName = "selection-ownership-\(UUID().uuidString)"
                    let runID = UUID()
                    await manager.installClientConnectionPolicy(
                        for: clientName,
                        windowID: fixture.contextA.window.windowID,
                        restrictedTools: [],
                        tabID: fixture.contextA.tabID,
                        runID: runID,
                        additionalTools: [],
                        purpose: .agentModeRun
                    )
                    let createdEndpoint = try await PersistentMCPTestEndpoint.make(
                        label: "selection-ownership",
                        networkManager: manager,
                        clientName: clientName,
                        requiredToolNames: [
                            MCPWindowToolName.readFile,
                            MCPWindowToolName.manageSelection
                        ]
                    )
                    endpoint = createdEndpoint
                    try await fixture.registerDomainWorkspace(fixture.contextA)
                    try await Self.activateWorkspace(for: fixture.contextA)
                    let bindResponse = try await createdEndpoint.callTool(
                        name: "bind_context",
                        arguments: ["op": "bind", "context_id": fixture.contextA.tabID.uuidString]
                    )
                    XCTAssertFalse(bindResponse.rawJSON.contains("\"isError\":true"), bindResponse.rawJSON)
                    await manager.setRunPurpose(.agentModeRun, for: createdEndpoint.connectionID)
                    await manager.debugSeedConnectionRunRouting(
                        connectionID: createdEndpoint.connectionID,
                        runID: runID,
                        purpose: .agentModeRun,
                        windowID: fixture.contextA.window.windowID
                    )
                    let registration = try await AppDomainRuntimeComposition.shared.runtime
                        .routingCoordinator.currentRegistration(connectionID: createdEndpoint.connectionID)
                    let routingOutcome = await AppDomainRuntimeComposition.shared.runtime.routingCoordinator.bind(
                        connection: registration,
                        binding: .runScoped(
                            runID: runID,
                            context: .init(
                                workspaceID: fixture.contextA.workspaceID,
                                contextID: fixture.contextA.tabID
                            )
                        ),
                        operationID: UUID()
                    )
                    XCTAssertTrue(
                        routingOutcome.disposition == .applied || routingOutcome.disposition == .unchanged,
                        routingOutcome.diagnostic ?? "Domain run routing was not established"
                    )
                    let clearResponse = try await createdEndpoint.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "clear"]
                    )
                    XCTAssertFalse(clearResponse.rawJSON.contains("\"isError\":true"), clearResponse.rawJSON)
                    let readTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": fixture.contextA.fileURL.path]
                        )
                    }
                    try await gate.waitUntilEntered(count: 1)
                    let readResponse = try await readTask.value
                    XCTAssertFalse(readResponse.rawJSON.contains("\"isError\":true"), readResponse.rawJSON)

                    let addTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.manageSelection,
                            arguments: [
                                "op": "add",
                                "paths": [secondURL.path],
                                "view": "files"
                            ]
                        )
                    }
                    let waiterRegistered = await Self.waitUntil {
                        server.readFileAutoSelectionDiagnosticsSnapshot().canonicalWaiterCount == 1
                    }
                    XCTAssertTrue(waiterRegistered)
                    await gate.release()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    let addResponse = try await addTask.value
                    XCTAssertFalse(addResponse.rawJSON.contains("\"isError\":true"), addResponse.rawJSON)

                    let getResponse = try await createdEndpoint.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: [
                            "op": "get",
                            "view": "files"
                        ]
                    )
                    let getText = try Self.toolResultText(getResponse)
                    XCTAssertTrue(getText.contains(fixture.contextA.fileURL.lastPathComponent), getText)
                    XCTAssertTrue(getText.contains(secondURL.lastPathComponent), getText)

                    let canonical = try XCTUnwrap(
                        server.tabContextByConnectionID[createdEndpoint.connectionID]?.selection
                    )
                    XCTAssertEqual(
                        Set(canonical.selectedPaths),
                        Set([fixture.contextA.fileURL.path, secondURL.path])
                    )
                    let mirrored = try XCTUnwrap(
                        fixture.contextA.window.workspaceManager.composeTab(with: fixture.contextA.tabID)?.selection
                    )
                    XCTAssertEqual(Set(mirrored.selectedPaths), Set(canonical.selectedPaths))

                    await Self.cleanupEndpoint(createdEndpoint, manager: manager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await gate.release()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// A read's selection update passes through the domain queue before it reaches the app's queue. While it waits in the
        /// first, the app doesn't know of it, so an export has to wait for the domain queue to include the file.
        func testExportsIncludeAReadWhoseSelectionIsWaitingToReachTheAppQueue() async throws {
            for tool in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                try await withLeasedFixture { fixture, endpoint in
                    let context = fixture.contextA
                    let server = context.window.mcpServer
                    let manager = context.window.workspaceManager
                    let runtime = AppDomainRuntimeComposition.shared.runtime
                    let queue = runtime.readSideEffectCoordinator
                    let exportURL = context.rootURL.appendingPathComponent("export-with-a-pending-read.md")
                    let gate = MCPExecutionIgnoringCancellationGate()
                    var replied: [String] = []

                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let registration = try await runtime.routingCoordinator
                        .currentRegistration(connectionID: endpoint.connectionID)
                    let handle = try await runtime.routingCoordinator.resolveReadContext(connection: registration)
                    XCTAssertEqual(handle.context.workspaceID, context.workspaceID, tool)
                    XCTAssertEqual(handle.context.contextID, context.tabID, tool)

                    // Returns once the queue's waiters wait for `expected`, or as soon as a call replies, because then it
                    // didn't wait.
                    @MainActor
                    func waitTargets(reaching expected: [UInt64]) async -> [UInt64] {
                        var targets: [UInt64] = []
                        _ = await Self.waitUntil {
                            targets = await queue.debugTerminalWaitTargets(handle: handle, effectClass: .selection)
                            return targets == expected || !replied.isEmpty
                        }
                        return targets
                    }

                    // Until the gate opens nothing here throws, so a failed check still opens it and both calls end.
                    let blocker = try await queue.submit(
                        handle: handle, effectClass: .selection, operationID: UUID(), fingerprint: "blocker"
                    ) { await gate.enterAndWait() }
                    let blockerIsRunning = await Self.waitUntil { await gate.enteredCount() == 1 }
                    XCTAssertTrue(blockerIsRunning, tool)

                    let read = Task { @MainActor in
                        defer { replied.append(MCPWindowToolName.readFile) }
                        return try await endpoint.callTool(
                            name: MCPWindowToolName.readFile, arguments: ["path": context.fileURL.path], timeoutSeconds: 30
                        )
                    }
                    let targetsOfTheRead = await waitTargets(reaching: [blocker.revision])
                    XCTAssertEqual(targetsOfTheRead, [blocker.revision], tool)
                    let revisionOfTheRead = blocker.revision + 1
                    let submittedByTheRead = try? await queue.highWaterRevision(for: handle, effectClass: .selection)
                    XCTAssertEqual(submittedByTheRead, revisionOfTheRead, tool)

                    let export = Task { @MainActor in
                        defer { replied.append(tool) }
                        return try await endpoint.callTool(
                            name: tool,
                            arguments: [
                                "op": "export",
                                "path": exportURL.path,
                                "copy_preset": "plan",
                                "operation_id": "export-with-a-pending-read-\(UUID().uuidString)",
                                "_rawJSON": true
                            ],
                            timeoutSeconds: 30
                        )
                    }
                    let targetsWithTheExport = await waitTargets(reaching: [blocker.revision, revisionOfTheRead])
                    XCTAssertEqual(targetsWithTheExport, [blocker.revision, revisionOfTheRead], tool)
                    let submittedInTotal = try? await queue.highWaterRevision(for: handle, effectClass: .selection)
                    XCTAssertEqual(submittedInTotal, revisionOfTheRead, tool)
                    XCTAssertEqual(server.readFileAutoSelectionDiagnosticsSnapshot().canonicalLaneCount, 0, tool)
                    XCTAssertEqual(manager.composeTab(with: context.tabID)?.selection.selectedPaths, [], tool)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path), tool)
                    XCTAssertEqual(replied, [], tool)

                    await gate.release()
                    let readResult = await read.result
                    let exportResult = await export.result
                    try await queue.wait(handle: handle, receipt: blocker)

                    let readText = try Self.toolResultText(readResult.get())
                    XCTAssertTrue(readText.contains(context.sentinel), "\(tool): \(readText)")
                    let exported = try exportResult.get()
                    XCTAssertFalse(exported.rawJSON.contains("\"isError\":true"), "\(tool): \(exported.rawJSON)")
                    XCTAssertEqual(
                        manager.composeTab(with: context.tabID)?.selection.selectedPaths, [context.fileURL.path], tool
                    )
                    let exportedContent = try String(contentsOf: exportURL, encoding: .utf8)
                    XCTAssertTrue(exportedContent.contains(context.sentinel), "\(tool): \(exportedContent)")
                }
            }
        }

        func testPromptExportPhaseAndDeliveryTracesShareCanonicalIdentity() async throws {
            #if DEBUG
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let traceDefaults = UserDefaults.standard
                    let traceKey = "enableMCPResponseDeliveryTrace"
                    let priorTraceValue = traceDefaults.object(forKey: traceKey)
                    let clock = MCPExportWatchdogManualClock()
                    let cases = [
                        (requestedName: "prompt", wireName: MCPWindowToolName.prompt),
                        (requestedName: "workspace_context", wireName: MCPWindowToolName.workspaceContext)
                    ]
                    var formattingGate: MCPExecutionIgnoringCancellationGate?
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    traceDefaults.set(true, forKey: traceKey)
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                    do {
                        for testCase in cases {
                            let executionRecorder = MCPExecutionTraceRecorder()
                            let pathSentinel = "export-trace-content-sentinel-\(testCase.requestedName)"
                            let requestID = endpoint.client.nextRequestIDForTesting()
                            let activeFormattingGate = MCPExecutionIgnoringCancellationGate()
                            formattingGate = activeFormattingGate
                            MCPResponseDeliveryTracer.resetDebugEvents()
                            MCPToolExecutionTracer.setTestSink { executionRecorder.append($0) }
                            await manager.debugSetResolvedToolOperationOverride(toolName: testCase.wireName) {
                                .object(["ok": .bool(true)])
                            }
                            await manager.debugSetBeforeToolResultFormattingForTesting { connectionID, toolName in
                                guard connectionID == endpoint.connectionID,
                                      toolName == testCase.wireName
                                else { return }
                                await activeFormattingGate.enterAndWait()
                            }

                            let activeResponseTask = Task {
                                try await endpoint.callTool(
                                    name: testCase.wireName,
                                    arguments: [
                                        "op": "export",
                                        "path": fixture.contextA.rootURL.appendingPathComponent(pathSentinel).path,
                                        "operation_id": "export-trace-correlation-\(UUID().uuidString)",
                                        "_rawJSON": true
                                    ]
                                )
                            }
                            responseTask = activeResponseTask
                            try await activeFormattingGate.waitUntilEntered(count: 1)
                            let responseDeliveryDeadline = try XCTUnwrap(
                                MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                    connectionID: endpoint.connectionID.uuidString,
                                    connectionGeneration: 1,
                                    requestID: .number(Int64(requestID))
                                ),
                                testCase.requestedName
                            )
                            XCTAssertEqual(
                                responseDeliveryDeadline.instant,
                                .seconds(MCPTimeoutPolicy.promptExportTotalEnvelopeSeconds),
                                testCase.requestedName
                            )
                            XCTAssertFalse(responseDeliveryDeadline.hasExpired, testCase.requestedName)
                            await activeFormattingGate.release()
                            _ = try await activeResponseTask.value
                            responseTask = nil
                            formattingGate = nil
                            await manager.debugSetBeforeToolResultFormattingForTesting(nil)

                            let executionEvents = executionRecorder.snapshot().filter {
                                $0.toolName == testCase.wireName
                            }
                            let provider = try XCTUnwrap(
                                executionEvents.first { $0.phase == .handlerCompleted },
                                testCase.requestedName
                            )
                            let requestIdentity = try XCTUnwrap(provider.requestIdentity, testCase.requestedName)
                            XCTAssertEqual(
                                requestIdentity.appInvocationID.flatMap(UUID.init(uuidString:)),
                                provider.invocationID,
                                testCase.requestedName
                            )
                            XCTAssertEqual(requestIdentity.jsonRPCRequestID, .number(Int64(requestID)))
                            XCTAssertNotNil(requestIdentity.connectionID, testCase.requestedName)

                            let phaseEvents = executionEvents.filter { $0.phase == .handlerPhaseTransition }
                            XCTAssertEqual(
                                phaseEvents.map { $0.handlerPhase?.phase },
                                [
                                    .promptExportFormatting,
                                    .promptExportFormatting,
                                    .promptExportPublication,
                                    .promptExportPublication
                                ],
                                testCase.requestedName
                            )
                            XCTAssertEqual(
                                phaseEvents.map { $0.handlerPhase?.transition },
                                [.started, .completed, .started, .completed],
                                testCase.requestedName
                            )
                            XCTAssertTrue(phaseEvents.allSatisfy {
                                $0.invocationID == provider.invocationID
                                    && $0.requestIdentity == requestIdentity
                                    && $0.toolName == testCase.wireName
                            }, testCase.requestedName)
                            XCTAssertFalse(phaseEvents.contains {
                                $0.description.contains(pathSentinel)
                            }, testCase.requestedName)

                            let matchesRequestIdentity: (MCPResponseDeliveryTraceEvent) -> Bool = {
                                $0.requestIdentity?.jsonRPCRequestID == requestIdentity.jsonRPCRequestID
                                    && $0.requestIdentity?.connectionID == requestIdentity.connectionID
                                    && $0.requestIdentity?.requestOrdinal == requestIdentity.requestOrdinal
                            }
                            let transportWriteCompleted = await Self.waitUntil {
                                MCPResponseDeliveryTracer.debugEventSnapshot().contains {
                                    $0.phase == "transport_write_completed" && matchesRequestIdentity($0)
                                }
                            }
                            XCTAssertTrue(
                                transportWriteCompleted,
                                "\(testCase.requestedName): transport_write_completed trace was not recorded within 10 seconds"
                            )
                            // The server clears the deadline in the same stretch that then emits this trace.
                            XCTAssertNil(
                                MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                    connectionID: endpoint.connectionID.uuidString,
                                    connectionGeneration: 1,
                                    requestID: .number(Int64(requestID))
                                ),
                                testCase.requestedName
                            )

                            let deliveryEvents = MCPResponseDeliveryTracer.debugEventSnapshot()
                            for phase in [
                                "handler_result_ready",
                                "sdk_encode_completed",
                                "transport_write_started",
                                "transport_write_completed"
                            ] {
                                let phaseEvents = deliveryEvents.filter { $0.phase == phase }
                                let event = try XCTUnwrap(deliveryEvents.first {
                                    $0.phase == phase && matchesRequestIdentity($0)
                                }, "\(testCase.requestedName): \(phase); candidates=\(phaseEvents)")
                                XCTAssertEqual(
                                    event.requestIdentity?.appInvocationID.flatMap(UUID.init(uuidString:)),
                                    provider.invocationID,
                                    testCase.requestedName
                                )
                                if phase == "handler_result_ready" {
                                    XCTAssertEqual(event.tool, testCase.wireName, testCase.requestedName)
                                }
                            }

                            MCPToolExecutionTracer.setTestSink(nil)
                            MCPResponseDeliveryTracer.resetDebugEvents()
                            await manager.debugSetResolvedToolOperationOverride(
                                toolName: testCase.wireName,
                                operation: nil
                            )
                        }

                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        if let priorTraceValue {
                            traceDefaults.set(priorTraceValue, forKey: traceKey)
                        } else {
                            traceDefaults.removeObject(forKey: traceKey)
                        }
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        await formattingGate?.release()
                        responseTask?.cancel()
                        if let responseTask {
                            _ = try? await responseTask.value
                        }
                        MCPToolExecutionTracer.setTestSink(nil)
                        MCPResponseDeliveryTracer.resetDebugEvents()
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        for canonicalName in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                            await manager.debugSetResolvedToolOperationOverride(
                                toolName: canonicalName,
                                operation: nil
                            )
                        }
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        if let priorTraceValue {
                            traceDefaults.set(priorTraceValue, forKey: traceKey)
                        } else {
                            traceDefaults.removeObject(forKey: traceKey)
                        }
                        await fixture.cleanup()
                        throw error
                    }
                }
            #else
                throw XCTSkip("Correlated tracer capture requires a DEBUG build")
            #endif
        }

        func testEarlyProtectedExportFailuresRetainDerivedOperationIDAsNotApplied() async throws {
            let runtime = AppDomainRuntimeComposition.shared.runtime
            let bindingInvoked = ProtectedMutationBindingInvocationProbe()
            let binding = MCPDomainToolBinding(
                definition: MCPDomainToolDefinition(
                    name: "prompt",
                    description: "test",
                    inputSchema: .object([:])
                )
            ) { _ in
                bindingInvoked.recordInvocation()
                return .object(["ok": .bool(true)])
            }
            let protectedBinding = runtime.protectedMutationProvider.protectedBinding(binding)
            let principal = DomainClientPrincipal(
                principalID: UUID(),
                stableKey: "test:early-export",
                displayName: "Early export test",
                kind: .appProxy,
                assurance: .verifiedProcess,
                processID: Int32(getpid()),
                runID: nil,
                provider: nil,
                verifiedIdentityFingerprint: "test:early-export"
            )

            for failure in ["authorization", "cancellation"] {
                let operationID = "early-\(failure)-\(UUID().uuidString)"
                let settlementProbe = ProtectedMutationSettlementProbe()
                let context = DomainToolInvocationSecurityContext(
                    principal: principal,
                    connectionID: UUID(),
                    connectionGeneration: 1,
                    invocationID: UUID(),
                    runtimeID: failure == "authorization" ? UUID() : runtime.identity.runtimeID,
                    runtimeGeneration: runtime.identity.lifecycleGeneration,
                    ephemeralGrantedToolNames: ["prompt"]
                )
                let task = Task {
                    try await MCPDomainProtectedMutationSettlementContext.$observer.withValue(
                        { settlementProbe.record($0) }
                    ) {
                        try await MCPDomainInvocationSecurityContext.$current.withValue(context) {
                            try await protectedBinding([
                                "op": .string("export"),
                                "operation_id": .string(operationID)
                            ])
                        }
                    }
                }
                if failure == "cancellation" {
                    task.cancel()
                }
                do {
                    _ = try await task.value
                    XCTFail("Expected early \(failure) failure")
                } catch is DomainMutationPolicyError where failure == "authorization" {
                    // Expected.
                } catch is CancellationError where failure == "cancellation" {
                    // Expected.
                }

                let settlement = try XCTUnwrap(settlementProbe.snapshot().last)
                XCTAssertEqual(settlement.operationID, operationID)
                XCTAssertEqual(settlement.state, .notApplied)
                let journal = try await runtime.mutationJournal.snapshot()
                XCTAssertFalse(journal.recordSnapshots.contains { $0.operationID == operationID })
            }
            XCTAssertFalse(bindingInvoked.wasInvoked)
        }

        func testApplyEditsFailureAfterCommitReturnsIndeterminateProtectedMutationMetadata() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let context = fixture.contextA
                let operationID = "edit-failed-after-commit-\(UUID().uuidString)"
                let targetURL = context.rootURL.appendingPathComponent("CreatedAfterCommit.txt")
                let rootFileService = await context.window.workspaceFileContextStore
                    .fileSystemServiceForTesting(rootID: context.rootID)
                let fileService = try XCTUnwrap(rootFileService)
                struct WriteFailedAfterCommit: Error {}
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    // The create's write fails in its detached worker, after the commit began.
                    await fileService.setCreateFileDataPreparationForTesting { _ in
                        throw WriteFailedAfterCommit()
                    }
                    let response = try await endpoint.callTool(
                        name: MCPWindowToolName.applyEdits,
                        arguments: [
                            "path": targetURL.path,
                            "rewrite": "created\n",
                            "on_missing": "create",
                            "operation_id": operationID,
                            "_rawJSON": true
                        ]
                    )
                    let payload = try Self.toolResultObject(response)
                    XCTAssertEqual(payload["code"] as? String, "protected_mutation_indeterminate_after_commit")
                    XCTAssertEqual(payload["mutation_state"] as? String, "indeterminate_after_commit")
                    XCTAssertEqual(payload["retryable"] as? Bool, false)
                    XCTAssertEqual(payload["operation_id"] as? String, operationID)
                    XCTAssertEqual(payload["tool"] as? String, MCPWindowToolName.applyEdits)
                    let record = try await Self.journalRecord(operationID: operationID)
                    XCTAssertEqual(
                        record.status.rawValue,
                        DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                    )

                    await fileService.setCreateFileDataPreparationForTesting(nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await fileService.setCreateFileDataPreparationForTesting(nil)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testPostCommitCancellationReturnsIndeterminateProtectedMutationMetadata() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let operationID = "post-commit-cancellation-\(UUID().uuidString)"
                let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                do {
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .afterDurableWrite else { return }
                        withUnsafeCurrentTask { task in
                            task?.cancel()
                        }
                    }
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: .verified(
                            processID: Int(getpid()),
                            fingerprint: "test:verified:post-commit-cancellation"
                        )
                    )
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let response = try await endpoint.callTool(
                        name: "workspace_context",
                        arguments: [
                            "op": "export",
                            "path": exportURL.path,
                            "operation_id": operationID,
                            "_rawJSON": true
                        ]
                    )
                    let payload = try Self.toolResultObject(response)
                    XCTAssertEqual(
                        payload["code"] as? String,
                        "protected_mutation_indeterminate_after_commit"
                    )
                    XCTAssertEqual(payload["settlement"] as? String, "error")
                    XCTAssertEqual(payload["mutation_state"] as? String, "indeterminate_after_commit")
                    XCTAssertEqual(payload["retryable"] as? Bool, false)
                    XCTAssertEqual(payload["operation_id"] as? String, operationID)
                    XCTAssertEqual(payload["tool"] as? String, "workspace_context")
                    XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
                    let record = try await Self.journalRecord(operationID: operationID)
                    XCTAssertEqual(
                        record.status.rawValue,
                        DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                    )

                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testPreWriteCancellationNeverWritesAndLeavesConnectionUsable() async throws {
            for toolName in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let manager = fixture.networkManager
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("prewrite-\(toolName).txt")
                    let afterWrite = ExportPhaseSignal()
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                            if phase == .beforeDurableWrite {
                                withUnsafeCurrentTask { $0?.cancel() }
                            } else if phase == .afterDurableWrite {
                                await afterWrite.mark()
                            }
                        }
                        let response = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": exportURL.path,
                                "operation_id": "prewrite-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let payload = try Self.toolResultObject(response)
                        XCTAssertEqual(payload["is_error"] as? Bool, true)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                        let didWrite = await afterWrite.isMarked()
                        XCTAssertFalse(didWrite)
                        let probe = try await endpoint.callTool(name: MCPWindowToolName.prompt, arguments: ["op": "get"])
                        XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testLargeExportsPublishDeterministicPhaseOrderAndLeaveConnectionUsable() async throws {
            for toolName in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let manager = fixture.networkManager
                    let marker = "RPCE_LARGE_EXPORT_\(toolName)"
                    let content = marker + "\n" + String(repeating: "0123456789abcdef\n", count: 32000)
                    let phases = ExportHandlerPhaseRecorder()
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("large-\(toolName).txt")
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let set = try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: ["op": "set", "text": content]
                        )
                        XCTAssertFalse(set.rawJSON.contains("\"isError\":true"), set.rawJSON)
                        MCPToolExecutionHandlerPhaseContext.setTestSink { phases.append($0) }
                        let response = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": exportURL.path,
                                "operation_id": "large-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let payload = try Self.toolResultObject(response)
                        XCTAssertNotEqual(payload["is_error"] as? Bool, true)
                        let exported = try String(contentsOf: exportURL, encoding: .utf8)
                        XCTAssertTrue(exported.contains(marker))
                        XCTAssertGreaterThanOrEqual(exported.lengthOfBytes(using: .utf8), 500_000)
                        XCTAssertEqual(phases.trace(), Self.expectedExportPhaseTrace)
                        let probe = try await endpoint.callTool(name: MCPWindowToolName.prompt, arguments: ["op": "get"])
                        XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)

                        MCPToolExecutionHandlerPhaseContext.setTestSink(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        MCPToolExecutionHandlerPhaseContext.setTestSink(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testPromptExportsUseBoundWorktreeDestinations() async throws {
            try await withBoundWorktreeExportFixture { fixture, endpoint, boundFixture in
                let promptVM = fixture.contextA.window.promptManager
                let previousDisplay = promptVM.filePathDisplayOption
                defer { promptVM.filePathDisplayOption = previousDisplay }
                let physical = "prompt-exports/physical-absolute.md"
                let logical = "prompt-exports/logical-absolute.md"
                let relative = "prompt-exports/bare-relative.md"
                let cases: [(tool: String, form: String, relativePath: String, destination: String, display: FilePathDisplay)] = [
                    (
                        MCPWindowToolName.workspaceContext,
                        "physical absolute",
                        physical,
                        boundFixture.worktreeRoot.appendingPathComponent(physical).path,
                        .relative
                    ),
                    (
                        MCPWindowToolName.prompt,
                        "logical absolute",
                        logical,
                        boundFixture.logicalRoot.appendingPathComponent(logical).path,
                        .full
                    ),
                    (MCPWindowToolName.workspaceContext, "bare relative", relative, relative, .relative)
                ]

                for exportCase in cases {
                    let label = "\(exportCase.tool), \(exportCase.form) destination, \(exportCase.display) display"
                    let marker = "RPCE_BOUND_WORKTREE_EXPORT_\(UUID().uuidString)"
                    let physicalURL = boundFixture.worktreeRoot.appendingPathComponent(exportCase.relativePath)
                    let canonicalURL = boundFixture.logicalRoot.appendingPathComponent(exportCase.relativePath)
                    let expectedReplyPath = exportCase.display == .full
                        ? canonicalURL.path
                        : "\(boundFixture.logicalRoot.lastPathComponent)/\(exportCase.relativePath)"
                    promptVM.filePathDisplayOption = exportCase.display
                    let set = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "set", "text": marker]
                    )
                    XCTAssertFalse(set.rawJSON.contains("\"isError\":true"), "\(label): \(set.rawJSON)")

                    let response = try await endpoint.callTool(
                        name: exportCase.tool,
                        arguments: [
                            "op": "export",
                            "path": exportCase.destination,
                            "operation_id": "bound-worktree-export-\(UUID().uuidString)",
                            "_rawJSON": true
                        ]
                    )
                    let payload = try Self.toolResultObject(response)
                    XCTAssertNotEqual(payload["is_error"] as? Bool, true, "\(label): \(response.rawJSON)")
                    let export = payload["export"] as? [String: Any]
                    XCTAssertEqual(export?["path"] as? String, expectedReplyPath, "\(label): reply path")
                    let exported = try? String(contentsOf: physicalURL, encoding: .utf8)
                    XCTAssertTrue(exported?.contains(marker) == true, "\(label): worktree file content")
                    XCTAssertFalse(
                        FileManager.default.fileExists(atPath: canonicalURL.path),
                        "\(label): the canonical checkout must stay untouched"
                    )

                    let read = try await endpoint.callTool(
                        name: MCPWindowToolName.readFile,
                        arguments: ["path": expectedReplyPath, "_rawJSON": true]
                    )
                    let readPayload = try Self.toolResultObject(read)
                    XCTAssertEqual(readPayload["content"] as? String, exported, "\(label): bound read-back \(read.rawJSON)")
                }
            }
        }

        func testPromptExportRejectsUnloadedBoundDestinationWithoutExternalFallback() async throws {
            try await withBoundWorktreeExportFixture { fixture, endpoint, boundFixture in
                let store = fixture.contextA.window.workspaceFileContextStore
                let resume = MCPExecutionIgnoringCancellationGate()
                var responseTask: Task<PersistentMCPTestRPCResponse, Error>?

                @MainActor
                func cleanup() async {
                    await resume.release()
                    _ = try? await responseTask?.value
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                }

                do {
                    let relativePath = "prompt-exports/unloaded-worktree.md"
                    let physicalURL = boundFixture.worktreeRoot.appendingPathComponent(relativePath)
                    let canonicalURL = boundFixture.logicalRoot.appendingPathComponent(relativePath)
                    let worktreeRootPath = StandardizedPath.absolute(boundFixture.worktreeRoot.path)
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .beforeDurableWrite else { return }
                        await resume.enterAndWait()
                    }
                    responseTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: [
                                "op": "export",
                                "path": physicalURL.path,
                                "operation_id": "unloaded-bound-worktree-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                    }
                    try await resume.waitUntilEntered(count: 1)

                    let loadedRoots = await store.rootRefs(scope: .allLoaded)
                    let worktreeRoot = try XCTUnwrap(loadedRoots.first { $0.standardizedFullPath == worktreeRootPath })
                    await store.unloadRoot(id: worktreeRoot.id)
                    let remainingRootPaths = await store.rootRefs(scope: .allLoaded).map(\.standardizedFullPath)
                    XCTAssertFalse(
                        remainingRootPaths.contains(worktreeRootPath),
                        "Precondition: the worktree root must be unloaded before the durable write"
                    )
                    XCTAssertTrue(FileManager.default.fileExists(atPath: boundFixture.worktreeRoot.path))
                    await resume.release()

                    let response = try await XCTUnwrap(responseTask).value
                    let payload = try Self.toolResultObject(response)
                    XCTAssertEqual(payload["is_error"] as? Bool, true, response.rawJSON)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: physicalURL.path))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: canonicalURL.path))

                    await cleanup()
                } catch {
                    await cleanup()
                    throw error
                }
            }
        }

        func testPipelinedSameToolDeadlinesFollowExactRequestIdentityWhenAdmissionReverses() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let firstAdmissionGate = MCPExecutionIgnoringCancellationGate()
                let secondFormattingGate = MCPExecutionIgnoringCancellationGate()
                let firstFormattingGate = MCPExecutionIgnoringCancellationGate()
                let formattingProbe = MCPPromptExportPhaseProbe()
                var firstTask: Task<PersistentMCPTestRPCResponse, Error>?
                var secondTask: Task<PersistentMCPTestRPCResponse, Error>?

                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let firstRequestID = endpoint.client.nextRequestIDForTesting()
                    let secondRequestID = firstRequestID + 1
                    let wallNowMilliseconds = Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
                    await manager.debugSetBeforeToolRequestIdentityClaimForTesting { connectionID, requestID in
                        guard connectionID == endpoint.connectionID,
                              requestID == .number(Int64(firstRequestID))
                        else { return }
                        await firstAdmissionGate.enterAndWait()
                    }
                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.prompt) {
                        .object(["ok": .bool(true)])
                    }
                    await manager.debugSetBeforeToolResultFormattingForTesting { connectionID, toolName in
                        guard connectionID == endpoint.connectionID,
                              toolName == MCPWindowToolName.prompt
                        else { return }
                        switch await formattingProbe.recordEntryAndReturnCount() {
                        case 1:
                            await secondFormattingGate.enterAndWait()
                        case 2:
                            await firstFormattingGate.enterAndWait()
                        default:
                            XCTFail("Unexpected additional formatting entry")
                        }
                    }
                    let activeFirstTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: [
                                "op": "export",
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "expires_at_unix_milliseconds": wallNowMilliseconds + 300_000
                                ]
                            ]
                        )
                    }
                    firstTask = activeFirstTask
                    try await firstAdmissionGate.waitUntilEntered(count: 1)

                    let activeSecondTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: [
                                "op": "export",
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "expires_at_unix_milliseconds": wallNowMilliseconds + 290_000
                                ]
                            ]
                        )
                    }
                    secondTask = activeSecondTask
                    try await secondFormattingGate.waitUntilEntered(count: 1)

                    XCTAssertNil(
                        MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                            connectionID: endpoint.connectionID.uuidString,
                            connectionGeneration: 1,
                            requestID: .number(Int64(firstRequestID))
                        )
                    )
                    let secondDeadline = try XCTUnwrap(
                        MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                            connectionID: endpoint.connectionID.uuidString,
                            connectionGeneration: 1,
                            requestID: .number(Int64(secondRequestID))
                        )
                    )
                    await secondFormattingGate.release()
                    _ = try await activeSecondTask.value
                    secondTask = nil

                    await firstAdmissionGate.release()
                    try await firstFormattingGate.waitUntilEntered(count: 1)
                    let firstDeadline = try XCTUnwrap(
                        MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                            connectionID: endpoint.connectionID.uuidString,
                            connectionGeneration: 1,
                            requestID: .number(Int64(firstRequestID))
                        )
                    )
                    XCTAssertGreaterThan(firstDeadline.instant, secondDeadline.instant)
                    XCTAssertNil(
                        MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                            connectionID: endpoint.connectionID.uuidString,
                            connectionGeneration: 1,
                            requestID: .number(Int64(secondRequestID))
                        )
                    )

                    await firstFormattingGate.release()
                    _ = try await activeFirstTask.value
                    firstTask = nil
                    await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                    await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                    await manager.debugSetResolvedToolOperationOverride(
                        toolName: MCPWindowToolName.prompt,
                        operation: nil
                    )
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await firstAdmissionGate.release()
                    await secondFormattingGate.release()
                    await firstFormattingGate.release()
                    firstTask?.cancel()
                    secondTask?.cancel()
                    if let firstTask {
                        _ = try? await firstTask.value
                    }
                    if let secondTask {
                        _ = try? await secondTask.value
                    }
                    await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                    await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                    await manager.debugSetResolvedToolOperationOverride(
                        toolName: MCPWindowToolName.prompt,
                        operation: nil
                    )
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testOuterDeadlineSuppressesFormattingAndObserverPublication() async throws {
            for boundary in ["formatting", "observer"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let connectionID = endpoint.connectionID
                    let manager = fixture.networkManager
                    let clock = MCPExportWatchdogManualClock()
                    let observerProbe = MCPToolEventObserverProbe()
                    let runID = UUID()
                    let operationID = "delivery-authority-\(boundary)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    var observerToken: UUID?
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                    var pendingError: Error?

                    @MainActor
                    func cleanup() async throws {
                        if let responseTask {
                            responseTask.cancel()
                            _ = try? await responseTask.value
                        }
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        await manager.debugSetBeforeToolCompletionObserversForTesting(nil)
                        await manager.debugSetResolvedToolOperationOverride(
                            toolName: MCPWindowToolName.prompt,
                            operation: nil
                        )
                        if let observerToken {
                            await manager.unregisterToolEventObserver(for: runID, token: observerToken)
                        }
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    }

                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        await manager.debugSeedConnectionRunRouting(
                            connectionID: endpoint.connectionID,
                            runID: runID,
                            windowID: fixture.contextA.window.windowID
                        )
                        observerToken = await manager.registerToolEventObserver(
                            for: runID,
                            observer: ServerNetworkManager.ToolEventObserver(
                                onCalled: { _, observedToolName, _ in
                                    guard observedToolName == MCPWindowToolName.prompt else { return }
                                    await observerProbe.recordCalled()
                                },
                                onCompleted: { _, observedToolName, _, _, _ in
                                    guard observedToolName == MCPWindowToolName.prompt else { return }
                                    await observerProbe.recordCompleted()
                                }
                            )
                        )
                        await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.prompt) {
                            .object(["ok": .bool(true)])
                        }
                        let expireDeliveryAuthority: @Sendable (UUID, String) async -> Void = {
                            hookedConnectionID,
                            hookedToolName in
                            guard hookedConnectionID == connectionID,
                                  hookedToolName == MCPWindowToolName.prompt
                            else { return }
                            try? await clock.advanceWithoutSleepers(
                                by: .seconds(MCPTimeoutPolicy.promptExportTotalEnvelopeSeconds)
                            )
                        }
                        if boundary == "formatting" {
                            await manager.debugSetBeforeToolResultFormattingForTesting(expireDeliveryAuthority)
                        } else {
                            await manager.debugSetBeforeToolCompletionObserversForTesting(expireDeliveryAuthority)
                        }
                        await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: MCPWindowToolName.prompt,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        await Self.assertSocketClosed(activeResponseTask, request: boundary)
                        responseTask = nil
                        let calledCount = await observerProbe.calledCount()
                        let completedCount = await observerProbe.completedCount()
                        XCTAssertEqual(calledCount, 1, boundary)
                        XCTAssertEqual(completedCount, 0, boundary)
                    } catch {
                        pendingError = error
                    }
                    do {
                        try await cleanup()
                    } catch {
                        if pendingError == nil {
                            pendingError = error
                        }
                    }
                    if let pendingError {
                        throw pendingError
                    }
                }
            }
        }

        func testServerBoundaryPreservesExportEnvelopeCompatibilityModes() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let exportCases: [(label: String, arguments: [String: Any])] = [
                        (
                            "malformed-wrapper",
                            [
                                "args": [
                                    "op": "export",
                                    "path": fixture.contextA.rootURL.appendingPathComponent("malformed-wrapper.md").path,
                                    "operation_id": "malformed-wrapper-\(UUID().uuidString)",
                                    MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: "malformed"
                                ],
                                "_rawJSON": true
                            ]
                        ),
                        (
                            "explicit-finite",
                            [
                                "op": "export",
                                "path": fixture.contextA.rootURL.appendingPathComponent("explicit-finite.md").path,
                                "operation_id": "explicit-finite-\(UUID().uuidString)",
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "timeout_mode": "explicit_finite"
                                ]
                            ]
                        ),
                        (
                            "explicit-unbounded",
                            [
                                "op": "export",
                                "path": fixture.contextA.rootURL.appendingPathComponent("explicit-unbounded.md").path,
                                "operation_id": "explicit-unbounded-\(UUID().uuidString)",
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "timeout_mode": "explicit_unbounded"
                                ]
                            ]
                        )
                    ]

                    for exportCase in exportCases {
                        let response = try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: exportCase.arguments
                        )
                        XCTAssertFalse(
                            response.rawJSON.contains("\"isError\":true"),
                            "\(exportCase.label): \(response.rawJSON)"
                        )
                        let payloadArguments = exportCase.arguments["args"] as? [String: Any]
                            ?? exportCase.arguments
                        let path = try XCTUnwrap(payloadArguments["path"] as? String)
                        let operationID = try XCTUnwrap(payloadArguments["operation_id"] as? String)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.applied.rawValue)
                    }

                    let nonExport = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: [
                            "op": "get",
                            MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: "malformed"
                        ]
                    )
                    XCTAssertFalse(nonExport.rawJSON.contains("\"isError\":true"), nonExport.rawJSON)
                    let probe = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "get"]
                    )
                    XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)

                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testUnixSocketRejectsExplicitNullIDAndPreservesEmptyStringIDForWatchdog() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let stringRequestID = ""
            let pingRequestID = 79
            let accepted = MCPExecutionOneShotSignal<Void>()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            try await transport.connect()

            let requestFrame = Data(
                "[{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}},{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}},{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\(pingRequestID),\"method\":\"ping\",\"params\":{}}]\n".utf8
            )
            let written = requestFrame.withUnsafeBytes { bytes in
                Darwin.write(peerFD, bytes.baseAddress, bytes.count)
            }
            XCTAssertEqual(written, requestFrame.count)
            await accepted.wait()

            let inbound = await transport.receive()
            var inboundIterator = inbound.makeAsyncIterator()
            let receivedFrame = try await inboundIterator.next()
            let forwardedFrame = try XCTUnwrap(receivedFrame)
            let forwardedBatch = try XCTUnwrap(
                JSONSerialization.jsonObject(with: forwardedFrame) as? [[String: Any]]
            )
            XCTAssertEqual(forwardedBatch.count, 3)
            XCTAssertFalse(forwardedBatch.contains { $0["id"] is NSNull })
            XCTAssertTrue(forwardedBatch.contains {
                $0["id"] as? String == stringRequestID && $0["method"] as? String == "tools/call"
            })
            XCTAssertTrue(forwardedBatch.contains {
                ($0["id"] as? NSNumber)?.intValue == pingRequestID && $0["method"] as? String == "ping"
            })
            XCTAssertTrue(forwardedBatch.contains {
                $0["id"] == nil && $0["method"] as? String == "notifications/initialized"
            })

            let invalidRequestObject = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Self.readJSONLines(from: peerFD, expectedCount: 1)[0]) as? [String: Any]
            )
            XCTAssertTrue(invalidRequestObject["id"] is NSNull)
            let invalidRequestError = try XCTUnwrap(invalidRequestObject["error"] as? [String: Any])
            XCTAssertEqual((invalidRequestError["code"] as? NSNumber)?.intValue, -32600)
            XCTAssertEqual(invalidRequestError["message"] as? String, "Invalid Request")

            let invocationID = UUID()
            let terminateControlFrame = try XCTUnwrap(
                RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                    reason: .toolExecutionWatchdog,
                    message: MCPExecutionWatchdogTerminalContext.message
                ).encodedJSONLine()
            )
            MCPResponseDeliveryTracer.resetDebugEvents()
            let terminalCount = await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                reason: "tool_execution_watchdog",
                toolName: MCPWindowToolName.prompt,
                handlerPhase: "provider_execution",
                invocationID: invocationID
            ), trailingControlFrame: terminateControlFrame)
            XCTAssertEqual(terminalCount, 2)

            let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 3)
            let terminalObjects = try terminalFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            XCTAssertEqual(terminalObjects[0]["id"] as? String, stringRequestID)
            XCTAssertEqual((terminalObjects[1]["id"] as? NSNumber)?.intValue, pingRequestID)
            for terminalFrame in terminalObjects.prefix(2) {
                let terminalError = try XCTUnwrap(terminalFrame["error"] as? [String: Any])
                XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                XCTAssertEqual(terminalData["tool_name"] as? String, MCPWindowToolName.prompt)
                XCTAssertEqual(terminalData["handler_phase"] as? String, "provider_execution")
                XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)
            }
            XCTAssertEqual(terminalObjects[2]["method"] as? String, RepoPromptControlMethod.terminate)
            let terminateParams = try XCTUnwrap(terminalObjects[2]["params"] as? [String: Any])
            XCTAssertEqual(terminateParams["reason"] as? String, TerminationReason.toolExecutionWatchdog.rawValue)

            let deliveredSnapshot = await transport.responseDeliverySnapshot()
            XCTAssertEqual(deliveredSnapshot.pendingRequestCount, 0)
            try await transport.send(Data(
                "[{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"result\":{\"content\":[]}},{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}},{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\(pingRequestID),\"result\":{}},{\"jsonrpc\":\"2.0\",\"id\":900,\"result\":{\"kept\":true}}]\n".utf8
            ))
            let lateResponseSnapshot = await transport.responseDeliverySnapshot()
            XCTAssertEqual(lateResponseSnapshot, deliveredSnapshot)
            let retainedFrame = try Self.readJSONLines(from: peerFD, expectedCount: 1)[0]
            let retainedBatch = try XCTUnwrap(
                JSONSerialization.jsonObject(with: retainedFrame) as? [[String: Any]]
            )
            XCTAssertEqual(retainedBatch.count, 2)
            XCTAssertEqual(retainedBatch[0]["method"] as? String, "notifications/progress")
            XCTAssertEqual((retainedBatch[1]["id"] as? NSNumber)?.intValue, 900)

            try await transport.send(Data(
                "{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"result\":{\"content\":[]}}\n".utf8
            ))
            XCTAssertTrue(MCPResponseDeliveryTracer.debugEventSnapshot().contains {
                $0.phase == "watchdog_late_response_suppressed" && $0.id == .string(stringRequestID)
            })

            await transport.disconnect()
            MCPResponseDeliveryTracer.resetDebugEvents()
        }

        func testUnixSocketWatchdogSealsWhileOrdinaryResponseWriteIsBackpressured() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let ordinaryWriteWouldBlock = MCPExecutionOneShotSignal<Void>()
            let ordinaryWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let releaseOrdinaryWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetOrdinaryWriteWouldBlockForTesting {
                ordinaryWriteWouldBlock.signal(())
                let result = releaseOrdinaryWriter.wait(timeout: .now() + 10)
                ordinaryWriterWasReleased.signal(result == .success)
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
            }
            try await transport.connect()

            var ordinaryResponseTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "[{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"ping\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\"77\",\"method\":\"ping\",\"params\":{}}]\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let fillerByteCount = try Self.fillSocketSendBuffer(fd: transportFD)
                XCTAssertGreaterThan(fillerByteCount, 0)

                let activeOrdinaryResponseTask = Task {
                    try await transport.send(Data(
                        "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{}}\n".utf8
                    ))
                }
                ordinaryResponseTask = activeOrdinaryResponseTask
                await ordinaryWriteWouldBlock.wait()

                let invocationID = UUID()
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: invocationID
                    ))
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()

                try Self.drainBytes(count: fillerByteCount, from: peerFD)
                releaseOrdinaryWriter.signal()
                let ordinaryWriterReleased = await ordinaryWriterWasReleased.wait()
                XCTAssertTrue(ordinaryWriterReleased)
                try await activeOrdinaryResponseTask.value
                ordinaryResponseTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                XCTAssertEqual(deliveredTerminalCount, 2)
                terminalTask = nil

                let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 2)
                let terminalObjects = try terminalFrames.map {
                    try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
                }
                XCTAssertEqual((terminalObjects[0]["id"] as? NSNumber)?.intValue, 77)
                XCTAssertEqual(terminalObjects[1]["id"] as? String, "77")
                for terminalObject in terminalObjects {
                    let terminalError = try XCTUnwrap(terminalObject["error"] as? [String: Any])
                    XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                    let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                    XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                    XCTAssertEqual(terminalData["tool_name"] as? String, MCPWindowToolName.prompt)
                    XCTAssertEqual(terminalData["handler_phase"] as? String, "provider_execution")
                    XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)
                }
                let deliveredSnapshot = await transport.responseDeliverySnapshot()
                XCTAssertEqual(deliveredSnapshot.pendingRequestCount, 0)
                let closeSnapshot = await transport.closeSnapshot()
                XCTAssertNil(closeSnapshot)

                await transport.debugSetOrdinaryWriteWouldBlockForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releaseOrdinaryWriter.signal()
                ordinaryResponseTask?.cancel()
                if let ordinaryResponseTask {
                    _ = try? await ordinaryResponseTask.value
                }
                terminalTask?.cancel()
                if let terminalTask {
                    _ = await terminalTask.value
                }
                await transport.debugSetOrdinaryWriteWouldBlockForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketWatchdogPreemptsQueuedUnrelatedFrameUntilTerminalDeliveryCompletes() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let watchdogSealHookWasReleased = MCPExecutionOneShotSignal<Bool>()
            let unrelatedWriterEntered = MCPExecutionOneShotSignal<Void>()
            let unrelatedWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let releaseWatchdogAfterSeal = DispatchSemaphore(value: 0)
            let releaseUnrelatedWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
                let result = releaseWatchdogAfterSeal.wait(timeout: .now() + 10)
                watchdogSealHookWasReleased.signal(result == .success)
            }
            await transport.debugSetBeforeOrdinaryWriteForTesting {
                unrelatedWriterEntered.signal(())
                let result = releaseUnrelatedWriter.wait(timeout: .now() + 10)
                unrelatedWriterWasReleased.signal(result == .success)
            }
            try await transport.connect()

            var unrelatedTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "{\"jsonrpc\":\"2.0\",\"id\":83,\"method\":\"ping\",\"params\":{}}\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let fillerByteCount = try Self.fillSocketSendBuffer(fd: transportFD)
                XCTAssertGreaterThan(fillerByteCount, 0)

                let terminateControlFrame = try XCTUnwrap(
                    RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                        reason: .toolExecutionWatchdog,
                        message: MCPExecutionWatchdogTerminalContext.message
                    ).encodedJSONLine()
                )
                let invocationID = UUID()
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: invocationID
                    ), trailingControlFrame: terminateControlFrame)
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()

                let activeUnrelatedTask = Task {
                    try await transport.send(Data(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"queued\":true}}\n".utf8
                    ))
                }
                unrelatedTask = activeUnrelatedTask
                await unrelatedWriterEntered.wait()

                // The unrelated post-seal send owns the actor while the watchdog is
                // released to queue its terminal writer behind it.
                releaseWatchdogAfterSeal.signal()
                let watchdogHookReleased = await watchdogSealHookWasReleased.wait()
                XCTAssertTrue(watchdogHookReleased)
                try Self.drainBytes(count: fillerByteCount, from: peerFD)
                releaseUnrelatedWriter.signal()
                let unrelatedHookReleased = await unrelatedWriterWasReleased.wait()
                XCTAssertTrue(unrelatedHookReleased)

                try await activeUnrelatedTask.value
                unrelatedTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                terminalTask = nil
                XCTAssertEqual(deliveredTerminalCount, 1)

                let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 2)
                let terminalErrorObject = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: terminalFrames[0]) as? [String: Any]
                )
                XCTAssertEqual((terminalErrorObject["id"] as? NSNumber)?.intValue, 83)
                let terminalError = try XCTUnwrap(terminalErrorObject["error"] as? [String: Any])
                XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)

                let controlObject = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: terminalFrames[1]) as? [String: Any]
                )
                XCTAssertEqual(controlObject["method"] as? String, RepoPromptControlMethod.terminate)
                XCTAssertFalse(terminalFrames.contains { frame in
                    String(decoding: frame, as: UTF8.self).contains("notifications/progress")
                })
                let closeSnapshot = await transport.closeSnapshot()
                XCTAssertNil(closeSnapshot)

                await transport.debugSetBeforeOrdinaryWriteForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releaseWatchdogAfterSeal.signal()
                releaseUnrelatedWriter.signal()
                unrelatedTask?.cancel()
                if let unrelatedTask {
                    _ = try? await unrelatedTask.value
                }
                terminalTask?.cancel()
                if let terminalTask {
                    _ = await terminalTask.value
                }
                await transport.debugSetBeforeOrdinaryWriteForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketWatchdogFailsClosedAfterPartialOrdinaryFrameWithoutAppendingTerminalBytes() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let writeMadeProgress = MCPExecutionOneShotSignal<Int>()
            let partialWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let releasePartialWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                writeMadeProgress.signal(bytesWritten)
                let result = releasePartialWriter.wait(timeout: .now() + 10)
                partialWriterWasReleased.signal(result == .success)
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
            }
            try await transport.connect()

            var ordinaryTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "{\"jsonrpc\":\"2.0\",\"id\":89,\"method\":\"ping\",\"params\":{}}\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let padding = String(repeating: "x", count: 1024 * 1024)
                let ordinaryJSON = "{\"jsonrpc\":\"2.0\",\"id\":89,\"result\":{\"padding\":\"\(padding)\"}}\n"
                let ordinaryFrame = Data(ordinaryJSON.utf8)
                let activeOrdinaryTask = Task {
                    try await transport.send(ordinaryFrame)
                }
                ordinaryTask = activeOrdinaryTask
                let progressedByteCount = await writeMadeProgress.wait()
                XCTAssertGreaterThan(progressedByteCount, 0)
                guard progressedByteCount < ordinaryFrame.count else {
                    throw NSError(
                        domain: "MCPExportWatchdogIntegrationTests",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Expected a partial first write, wrote \(progressedByteCount)/\(ordinaryFrame.count) bytes."]
                    )
                }

                let terminateControlFrame = try XCTUnwrap(
                    RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                        reason: .toolExecutionWatchdog,
                        message: MCPExecutionWatchdogTerminalContext.message
                    ).encodedJSONLine()
                )
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: UUID()
                    ), trailingControlFrame: terminateControlFrame)
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()
                releasePartialWriter.signal()
                let partialWriterReleased = await partialWriterWasReleased.wait()
                XCTAssertTrue(partialWriterReleased)

                do {
                    try await activeOrdinaryTask.value
                    XCTFail("Expected sealing after partial progress to fail the transport closed")
                } catch {
                    XCTAssertTrue(String(describing: error).contains("partial socket frame"), String(describing: error))
                }
                ordinaryTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                XCTAssertEqual(deliveredTerminalCount, 0)
                terminalTask = nil

                let transportCloseSnapshot = await transport.closeSnapshot()
                let closeSnapshot = try XCTUnwrap(transportCloseSnapshot)
                XCTAssertEqual(closeSnapshot.cause, .writeFailure)
                XCTAssertTrue(closeSnapshot.errorDescription?.contains("partial socket frame") == true)

                let wireBytes = try Self.readBytesUntilEOF(from: peerFD)
                XCTAssertEqual(wireBytes.count, progressedByteCount)
                XCTAssertEqual(wireBytes, Data(ordinaryFrame.prefix(progressedByteCount)))
                XCTAssertNil(wireBytes.range(of: Data("\"code\":-32000".utf8)))
                XCTAssertNil(wireBytes.range(of: Data(RepoPromptControlMethod.terminate.utf8)))

                await transport.debugSetAfterWriteProgressForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releasePartialWriter.signal()
                ordinaryTask?.cancel()
                if let ordinaryTask {
                    _ = try? await ordinaryTask.value
                }
                terminalTask?.cancel()
                if let terminalTask {
                    _ = await terminalTask.value
                }
                await transport.debugSetAfterWriteProgressForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketPublishesDistinctCorrelationIdentityBeforeImmediateDispatch() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let rawConnectionID = UUID()
            let correlationConnectionID = "correlation-\(UUID().uuidString)"
            XCTAssertNotEqual(rawConnectionID.uuidString, correlationConnectionID)
            let beforeOffer = MCPExecutionOneShotSignal<Void>()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: rawConnectionID,
                correlationConnectionID: correlationConnectionID,
                connectionGeneration: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                beforeOffer.signal(())
            }
            try await transport.connect()
            let receiveTask = Task {
                var iterator = await transport.receive().makeAsyncIterator()
                return try await iterator.next()
            }
            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":79,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}}\n".utf8
            )
            let written = requestFrame.withUnsafeBytes { bytes in
                Darwin.write(peerFD, bytes.baseAddress, bytes.count)
            }
            XCTAssertEqual(written, requestFrame.count)
            await beforeOffer.wait()

            let identity = try XCTUnwrap(
                MCPRequestTimelineRegistry.shared.claimToolRequest(
                    connectionID: rawConnectionID.uuidString,
                    originalToolName: MCPWindowToolName.prompt
                )
            )
            XCTAssertEqual(identity.connectionID, correlationConnectionID)
            XCTAssertNotEqual(identity.connectionID, rawConnectionID.uuidString)
            XCTAssertEqual(identity.jsonRPCRequestID, .number(79))
            _ = try await receiveTask.value
            await transport.disconnect()
        }

        func testUnixSocketResponseDeliveryDeadlineStopsProgressingWriteAtAbsoluteDeadline() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let connectionID = UUID()
            let clock = MCPResponseDeliveryManualClock()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: connectionID,
                connectionGeneration: 1,
                writeStallTimeout: 60,
                writePollIntervalMilliseconds: 1
            )
            try await transport.connect()
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                clock.recordProgress(bytesWritten: bytesWritten, advancingTo: .seconds(10))
            }

            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"export\"}}}\n".utf8
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.recordAcceptedClientFrame(
                requestFrame,
                connectionID: connectionID.uuidString,
                connectionGeneration: 1
            )
            let token = try XCTUnwrap(
                MCPExportResponseDeliveryDeadlineRegistry.shared.claimToolRequest(
                    connectionID: connectionID.uuidString,
                    connectionGeneration: 1,
                    requestID: .number(77)
                )
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.install(
                .init(instant: .seconds(10), now: { clock.value() }),
                for: token
            )
            let payload = String(repeating: "x", count: 8 * 1024 * 1024)
            let response = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"\(payload)\"}]}}".utf8
            )

            do {
                try await transport.send(response)
                XCTFail("Expected the absolute response-delivery deadline to close the transport")
            } catch {
                XCTAssertTrue(String(describing: error).contains("absolute deadline"), String(describing: error))
            }
            XCTAssertGreaterThan(clock.progressBytes(), 0)
            let closeCause = await transport.closeSnapshot()?.cause
            XCTAssertEqual(closeCause, .writeFailure)
            await transport.disconnect()
        }

        func testUnixSocketResponseDeliveryDeadlineRejectsFinalChunkAtExactExpiry() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let connectionID = UUID()
            let clock = MCPResponseDeliveryManualClock()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: connectionID,
                connectionGeneration: 1
            )
            try await transport.connect()

            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":78,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"export\"}}}\n".utf8
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.recordAcceptedClientFrame(
                requestFrame,
                connectionID: connectionID.uuidString,
                connectionGeneration: 1
            )
            let token = try XCTUnwrap(
                MCPExportResponseDeliveryDeadlineRegistry.shared.claimToolRequest(
                    connectionID: connectionID.uuidString,
                    connectionGeneration: 1,
                    requestID: .number(78)
                )
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.install(
                .init(instant: .seconds(10), now: { clock.value() }),
                for: token
            )
            let response = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":78,\"result\":{\"content\":[]}}".utf8
            )
            let framedByteCount = response.count + 1
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                clock.recordProgress(bytesWritten: bytesWritten, advancingTo: .zero)
                if clock.progressBytes() == framedByteCount {
                    clock.advance(to: .seconds(10))
                }
            }

            do {
                try await transport.send(response)
                XCTFail("Expected exact-expiry final chunk to fail delivery")
            } catch {
                XCTAssertTrue(String(describing: error).contains("absolute deadline"), String(describing: error))
            }
            XCTAssertEqual(clock.progressBytes(), framedByteCount)
            let closeCause = await transport.closeSnapshot()?.cause
            XCTAssertEqual(closeCause, .writeFailure)
            await transport.disconnect()
        }

        func testSocketTransportRejectsMalformedToolArgumentsAndAnnotatesOmittedArguments() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let recorder = MCPExecutionTraceRecorder()
                MCPToolExecutionTracer.setTestSink { recorder.append($0) }

                do {
                    for toolName in ["prompt", "workspace_context"] {
                        for malformedArguments: Any in ["get", ["op", "get"]] {
                            let response = try await endpoint.client.request(
                                method: "tools/call",
                                params: [
                                    "name": toolName,
                                    "arguments": malformedArguments
                                ]
                            )
                            let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
                            let object = try XCTUnwrap(
                                JSONSerialization.jsonObject(with: data) as? [String: Any]
                            )
                            let error = try XCTUnwrap(object["error"] as? [String: Any])
                            XCTAssertEqual((error["code"] as? NSNumber)?.intValue, -32603, toolName)
                            XCTAssertNil(object["result"], toolName)
                        }
                        XCTAssertFalse(recorder.snapshot().contains {
                            $0.toolName == toolName && $0.phase == .started
                        }, toolName)

                        // Omitted arguments still need an injected transport identity so dispatch can
                        // correlate the SDK-decoded request with its originating socket frame.
                        let requestID = endpoint.client.nextRequestIDForTesting()
                        let identityClaim = MCPExecutionOneShotSignal<JSONRPCBridgeID>()
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting { connectionID, requestID in
                            guard connectionID == endpoint.connectionID else { return }
                            identityClaim.signal(requestID)
                        }
                        let response = try await endpoint.client.request(
                            method: "tools/call",
                            params: ["name": toolName]
                        )
                        let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
                        let object = try XCTUnwrap(
                            JSONSerialization.jsonObject(with: data) as? [String: Any]
                        )
                        XCTAssertNotNil(object["result"], toolName)
                        XCTAssertNil(object["error"], toolName)
                        let claimedRequestID = await identityClaim.wait()
                        XCTAssertEqual(
                            claimedRequestID,
                            .number(Int64(requestID)),
                            toolName
                        )
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                    }

                    MCPToolExecutionTracer.setTestSink(nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    MCPToolExecutionTracer.setTestSink(nil)
                    await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        private static let expectedExportPhaseTrace = [
            "protected_mutation.authorization:started",
            "protected_mutation.journal_begin:started",
            "prompt_export.selection_drain:started",
            "prompt_export.selection_drain:completed",
            "prompt_export.preset_resolution:started",
            "prompt_export.preset_resolution:completed",
            "prompt_export.content_assembly:started",
            "prompt_export.content_assembly:completed",
            "prompt_export.metadata_assembly:started",
            "prompt_export.metadata_assembly:completed",
            "prompt_export.destination_authorization:started",
            "prompt_export.destination_authorization:completed",
            "prompt_export.durable_write:started",
            "protected_mutation.physical_admission:started",
            "protected_mutation.commit_preparation:started",
            "protected_mutation.physical_guard:started",
            "filesystem_mutation.io_wait:started",
            "workspace_store.edit_publication:started",
            "prompt_export.durable_write:completed",
            "prompt_export.ingress_wait:started",
            "prompt_export.ingress_wait:completed",
            "prompt_export.reply_assembly:started",
            "prompt_export.reply_assembly:completed",
            "protected_mutation.journal_finalization:started",
            "prompt_export.formatting:started",
            "prompt_export.formatting:completed",
            "prompt_export.publication:started",
            "prompt_export.publication:completed"
        ]

        private static func prepareProtectedExportFixture(
            _ fixture: PersistentMCPTestFixture,
            endpoint: PersistentMCPTestEndpoint,
            bindTab: Bool = true
        ) async throws {
            let context = fixture.contextA
            let workspace = try XCTUnwrap(
                context.window.workspaceManager.workspaces.first { $0.id == context.workspaceID }
            )
            let client = DomainWorkspaceAuthorityClient(
                store: AppDomainRuntimeComposition.shared.runtime.workspaceStore,
                windowID: context.window.windowID
            )
            _ = try await client.registerForRead(
                workspace,
                fileURL: context.rootURL.appendingPathComponent("fixture.repoprompt-workspace")
            )
            await fixture.networkManager.debugSetDomainPeerIdentityForTesting(
                connectionID: endpoint.connectionID,
                identity: .verified(
                    processID: Int(getpid()),
                    fingerprint: "test:verified:prompt-export-watchdog"
                )
            )
            try await activateWorkspace(for: context)
            guard bindTab else { return }
            try await Self.bindTab(context.tabID, endpoint: endpoint, context: context)
        }

        /// Adds a tab that stays in the background to context A's workspace. Call it before
        /// `prepareProtectedExportFixture`, which registers the workspace and loads its tabs.
        private static func appendBackgroundTab(
            _ tabID: UUID,
            promptText: String = "",
            to context: PersistentMCPTestContext
        ) throws {
            let manager = context.window.workspaceManager
            let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == context.workspaceID })
            manager.workspaces[workspaceIndex].composeTabs.append(
                ComposeTabState(id: tabID, name: "Background", promptText: promptText)
            )
        }

        /// Runs `operation` while context A's active tab neither stores nor publishes snapshots, then asserts
        /// that none was published. The app still stores typed text after a moment, so `operation` has to type
        /// right before the call it tests commits. While `applyingTabID`, another tab, has an apply in progress, the active
        /// tab's snapshots aren't published, so a connection's mirror has nothing to copy.
        private static func withActiveTabPublicationHeld(
            _ context: PersistentMCPTestContext,
            applyingTabID: UUID,
            _ operation: @MainActor () async throws -> Void
        ) async throws {
            let manager = context.window.workspaceManager
            manager.setSnapshotsSuspended(true, forTabID: context.tabID)
            manager.beginApplyingTabContext(forTabID: applyingTabID)
            defer {
                manager.endApplyingTabContext(forTabID: applyingTabID)
                manager.setSnapshotsSuspended(false, forTabID: context.tabID)
            }
            var publishedPrompts: [String] = []
            let watch = manager.composeTabSnapshotPublisher(for: context.tabID)
                .sink { publishedPrompts.append($0.promptText) }
            defer { watch.cancel() }
            try await operation()
            XCTAssertEqual(publishedPrompts, [], "the active tab published a snapshot while publication was held")
        }

        private static func bindTab(
            _ tabID: UUID,
            endpoint: PersistentMCPTestEndpoint,
            context: PersistentMCPTestContext
        ) async throws {
            let bindResponse = try await endpoint.callTool(
                name: "bind_context",
                arguments: ["op": "bind", "context_id": tabID.uuidString]
            )
            let bindText = try toolResultText(bindResponse)
            XCTAssertFalse(bindText.contains("Error:"), bindText)
            await context.window.mcpServer.domainRoutingPublishTask?.value
        }

        /// Lets a real `context_builder` call on context A's window reach the synthetic provider and
        /// commit through the DEBUG path for a run without a final-context connection. The Agent
        /// Models profile it writes applies only to the fixture's freshly generated workspace ID.
        private static func prepareSyntheticContextBuilderRun(
            _ context: PersistentMCPTestContext,
            receipts: ContextBuilderCommitReceipts,
            followUpModel: AIModel? = nil,
            validate: @escaping @MainActor @Sendable () async -> Void = {}
        ) {
            let window = context.window
            window.apiSettingsViewModel.isClaudeCodeConnected = true
            window.apiSettingsViewModel.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
            let settings = GlobalSettingsStore.shared
            var profile = settings.effectiveAgentModelsProfile(workspaceID: context.workspaceID)
            profile.contextBuilderAgentRaw = AgentProviderKind.claudeCode.rawValue
            profile = profile.replacingContextBuilderModel(
                AgentModel.claudeSonnet.rawValue,
                for: AgentProviderKind.claudeCode.rawValue
            )
            settings.setWorkspaceAgentModelsProfile(workspaceID: context.workspaceID, profile: profile)
            window.contextBuilderAgentViewModel.installRunTestHooks(
                ContextBuilderAgentViewModel.RunTestHooks(
                    beforeProcessingProviderEvent: nil,
                    providerEventDisposition: nil,
                    teardownCompleted: nil,
                    allowSyntheticRoutingWithoutFinalContext: true,
                    resolveMCPFollowUpModel: followUpModel.map { model in
                        { _ in (model: model, chatPresetID: nil, mcpControlInfo: nil) }
                    },
                    validateContextBuilderProviders: validate,
                    committedTabSnapshotCaptured: { _, snapshot in
                        receipts.values.append(snapshot)
                    }
                )
            )
        }

        /// A provider stream that delivers `text` and then completes.
        private static func completedOracleStream(_ text: String) -> AsyncThrowingStream<ChatStreamOutput, Error> {
            AsyncThrowingStream { continuation in
                continuation.yield(ChatStreamOutput(text: text, reasoning: nil, tokens: ChatTokenInfo()))
                continuation.yield(ChatStreamOutput(
                    text: "",
                    reasoning: nil,
                    tokens: ChatTokenInfo(),
                    terminalOutcome: .completed
                ))
                continuation.finish()
            }
        }

        /// Calls `context_builder` and returns its raw JSON result.
        @discardableResult
        private static func callContextBuilder(
            _ endpoint: PersistentMCPTestEndpoint,
            instructions: String,
            responseType: String = "clarify",
            contextID: UUID? = nil,
            exportResponse: Bool = false
        ) async throws -> PersistentMCPTestRPCResponse {
            var arguments: [String: Any] = ["instructions": instructions, "response_type": responseType, "_rawJSON": true]
            if exportResponse {
                arguments["export_response"] = true
            }
            if let contextID {
                arguments["context_id"] = contextID.uuidString
            }
            let response = try await endpoint.callTool(
                name: MCPWindowToolName.contextBuilder,
                arguments: arguments,
                timeoutSeconds: 30
            )
            XCTAssertFalse(response.rawJSON.contains("\"isError\":true"), response.rawJSON)
            return response
        }

        /// Two Git repositories loaded after context A's own root, which isn't a Git repository, so
        /// repository A is the first loaded Git root. Each repository's file carries an uncommitted
        /// line with its own marker.
        private struct ReviewGitRoots {
            static let uncommittedMarkerA = "OUTSIDE_REVIEW_UNCOMMITTED_MARKER_A"
            static let uncommittedMarkerB = "OUTSIDE_REVIEW_UNCOMMITTED_MARKER_B"

            let repositories: ReviewGitRepositoryFixture
            let rootA: URL
            let rootB: URL
            let store: WorkspaceFileContextStore
            var rootIDs: [UUID] = []

            var fileA: URL {
                rootA.appendingPathComponent("A.swift")
            }

            var fileB: URL {
                rootB.appendingPathComponent("B.swift")
            }

            /// The repositories as the `git` tool lists them, in load order.
            func descriptors() async throws -> (a: GitRepoDescriptor, b: GitRepoDescriptor) {
                let resolvedA = await VCSService.shared.resolveRepo(from: rootA)
                let resolvedB = await VCSService.shared.resolveRepo(from: rootB)
                return try (
                    GitRepoDescriptor(rootURL: XCTUnwrap(resolvedA).rootURL),
                    GitRepoDescriptor(rootURL: XCTUnwrap(resolvedB).rootURL)
                )
            }

            @MainActor
            func release() async {
                for rootID in rootIDs {
                    await store.unloadRoot(id: rootID)
                }
                repositories.cleanup()
            }
        }

        /// Runs `body` on a leased fixture whose context A also loads two Git repositories, with
        /// context A's window built on `provider`. The repositories are unloaded and removed after
        /// `body` returns or throws.
        private func withReviewGitRoots(
            _ provider: ContextBuilderRoutedReplyProvider,
            _ body: @MainActor (PersistentMCPTestFixture, PersistentMCPTestEndpoint, ReviewGitRoots) async throws -> Void
        ) async throws {
            try await withLeasedFixture(contextBuilderProviderFactory: { _, _, _, _ in provider }) { fixture, endpoint in
                let context = fixture.contextA
                let repositories = try ReviewGitRepositoryFixture(name: "outside-review", parentDirectory: fixture.rootURL)
                let rootA = try repositories.makeRepository(named: "repository-a", files: ["A.swift": "// repository A"])
                let rootB = try repositories.makeRepository(named: "repository-b", files: ["B.swift": "// repository B"])
                try repositories.write(
                    "// repository A\n// \(ReviewGitRoots.uncommittedMarkerA)\n",
                    to: "A.swift",
                    at: rootA
                )
                try repositories.write(
                    "// repository B\n// \(ReviewGitRoots.uncommittedMarkerB)\n",
                    to: "B.swift",
                    at: rootB
                )
                var roots = ReviewGitRoots(
                    repositories: repositories,
                    rootA: rootA,
                    rootB: rootB,
                    store: context.window.workspaceFileContextStore
                )
                do {
                    for root in [rootA, rootB] {
                        let record = try await WorkspaceRootLoadTestSupport.loadRootMatchingCurrentFileSystemSettings(
                            in: context.window,
                            path: root.path
                        )
                        roots.rootIDs.append(record.id)
                    }
                    let manager = context.window.workspaceManager
                    let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == context.workspaceID })
                    manager.workspaces[workspaceIndex].repoPaths.append(contentsOf: [rootA.path, rootB.path])
                    try await body(fixture, endpoint, roots)
                } catch {
                    await roots.release()
                    throw error
                }
                await roots.release()
            }
        }

        /// Gives the tab an Agent session whose worktree bindings read as unhydrated until the
        /// window's resolver hydrates them, as a persisted session's bindings do after relaunch.
        /// Returns the session's ID, under which a lookup registers the worktrees of `bindings`.
        @discardableResult
        private func attachUnhydratedAgentSession(
            to tabID: UUID,
            in context: PersistentMCPTestContext,
            hydratingTo bindings: [AgentSessionWorktreeBinding] = []
        ) throws -> UUID {
            let manager = context.window.workspaceManager
            let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == context.workspaceID })
            let tabIndex = try XCTUnwrap(
                manager.workspaces[workspaceIndex].composeTabs.firstIndex { $0.id == tabID }
            )
            let sessionID = UUID()
            manager.workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = sessionID

            let bindingState = AgentWorktreeBindingStateBox()
            let server = context.window.mcpServer
            let previousProvider = server.agentWorktreeBindingStateProvider
            let previousResolver = server.agentWorktreeBindingStateResolver
            server.agentWorktreeBindingStateProvider = { _, _ in bindingState.value }
            server.agentWorktreeBindingStateResolver = { _, _ in
                bindingState.value = .hydrated(bindings)
                return bindingState.value
            }
            addTeardownBlock { @MainActor in
                server.agentWorktreeBindingStateProvider = previousProvider
                server.agentWorktreeBindingStateResolver = previousResolver
            }
            return sessionID
        }

        private static func worktreeBinding(logicalRoot: URL, worktreeRoot: URL) -> AgentSessionWorktreeBinding {
            AgentSessionWorktreeBinding(
                id: "prompt-export-binding",
                repositoryID: "prompt-export-repo",
                repoKey: logicalRoot.path,
                logicalRootPath: logicalRoot.path,
                logicalRootName: logicalRoot.lastPathComponent,
                worktreeID: "prompt-export-worktree",
                worktreeRootPath: worktreeRoot.path,
                worktreeName: worktreeRoot.lastPathComponent,
                branch: "bugfix/prompt-export",
                source: "test"
            )
        }

        private static func seedSelection(
            _ files: [URL],
            tabID: UUID,
            context: PersistentMCPTestContext
        ) async {
            _ = await context.window.selectionCoordinator.persistSelection(
                StoredSelection(selectedPaths: files.map(\.path)),
                for: WorkspaceSelectionIdentity(workspaceID: context.workspaceID, tabID: tabID),
                source: .runtimeMutation,
                mirrorToUIIfActive: false
            )
        }

        /// Records the frozen tab context each discovery run queues for its MCP connection, read
        /// while the synthetic agent streams, then runs `afterCapture`. The queue is a value, so
        /// reading a copy leaves the run's context queued.
        private static func captureFrozenDiscoveryContexts(
            _ provider: ContextBuilderRoutedReplyProvider,
            server: MCPServerViewModel,
            afterCapture: (@MainActor @Sendable (UUID) async -> Void)? = nil
        ) throws -> FrozenDiscoveryContexts {
            let clientName = try XCTUnwrap(AgentProviderKind.claudeCode.mcpClientNameHint)
            let captured = FrozenDiscoveryContexts()
            provider.setDiscoveryHook { runID in
                var pending = server.pendingRunScopedTabContexts
                if let context = pending.popByRunID(clientName: clientName, runID: runID).context {
                    captured.values.append(context)
                }
                await afterCapture?(runID)
            }
            return captured
        }

        private static func promptGetText(_ endpoint: PersistentMCPTestEndpoint) async throws -> String? {
            let response = try await endpoint.callTool(
                name: MCPWindowToolName.prompt,
                arguments: ["op": "get", "_rawJSON": true]
            )
            return try promptReplyText(response)
        }

        /// The prompt text of a `prompt` reply requested with `_rawJSON`.
        private static func promptReplyText(_ response: PersistentMCPTestRPCResponse) throws -> String? {
            let reply = try toolResultObject(response)["prompt"] as? [String: Any]
            return reply?["prompt"] as? String
        }

        /// The text of every `<user_instructions>` block in exported content. A preset can repeat the
        /// block at the top, so callers compare the set.
        private static func userInstructionsBlocks(in content: String) -> Set<String> {
            let pattern = try? NSRegularExpression(
                pattern: "<user_instructions[^>]*>\\n(.*?)\\n</user_instructions>",
                options: [.dotMatchesLineSeparators]
            )
            let range = NSRange(content.startIndex..., in: content)
            let matches = pattern?.matches(in: content, range: range) ?? []
            return Set(matches.compactMap { match in
                Range(match.range(at: 1), in: content).map { String(content[$0]) }
            })
        }

        /// Runs `body` on a leased fixture, with context A's window built on
        /// `contextBuilderProviderFactory` when one is given. Shared cleanup runs after `body` returns
        /// or throws, so `body` must first undo its own changes, including any endpoint it adds.
        /// `assertCleanedUp()` runs only when `body` succeeds.
        private func withLeasedFixture(
            contextBuilderProviderFactory: ContextBuilderAgentViewModel.ProviderFactory? = nil,
            _ body: @MainActor (PersistentMCPTestFixture, PersistentMCPTestEndpoint) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime,
                    contextBuilderProviderFactory: contextBuilderProviderFactory
                )
                do {
                    try await body(fixture, fixture.endpointA())
                } catch {
                    await fixture.cleanup()
                    throw error
                }
                await fixture.cleanup()
                try await fixture.assertCleanedUp()
            }
        }

        private struct BoundWorktreeExportFixture {
            let logicalRoot: URL
            let worktreeRoot: URL
            let logicalRootID: UUID
            let sessionID: UUID
            let store: WorkspaceFileContextStore

            @MainActor
            func release() async {
                await WorkspaceRootBindingProjectionMaterializer(store: store).release(sessionID: sessionID)
                await store.unloadRoot(id: logicalRootID)
            }
        }

        /// Runs `body` on a leased fixture whose context A has a bound worktree prepared for
        /// export. Shared cleanup runs after `body` returns or throws, so `body` must first
        /// undo its own changes. `assertCleanedUp()` runs only when `body` succeeds.
        private func withBoundWorktreeExportFixture(
            _ body: @MainActor (
                PersistentMCPTestFixture,
                PersistentMCPTestEndpoint,
                BoundWorktreeExportFixture
            ) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                var endpoint: PersistentMCPTestEndpoint?
                var bound: BoundWorktreeExportFixture?

                @MainActor
                func cleanup() async {
                    await bound?.release()
                    if let endpoint {
                        await fixture.networkManager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                    }
                    await fixture.cleanup()
                }

                do {
                    let leasedEndpoint = try fixture.endpointA()
                    endpoint = leasedEndpoint
                    let boundFixture = try await prepareBoundWorktreeExportFixture(fixture, endpoint: leasedEndpoint)
                    bound = boundFixture
                    try await body(fixture, leasedEndpoint, boundFixture)
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
                try await fixture.assertCleanedUp()
            }
        }

        /// Adds a second visible root to context A and binds the tab's agent session to a
        /// worktree of it through the window's binding-state closures, then prepares export.
        private func prepareBoundWorktreeExportFixture(
            _ fixture: PersistentMCPTestFixture,
            endpoint: PersistentMCPTestEndpoint
        ) async throws -> BoundWorktreeExportFixture {
            let context = fixture.contextA
            let workspaceManager = context.window.workspaceManager
            let logicalRoot = fixture.rootURL.appendingPathComponent("bound-export-secondary", isDirectory: true)
            let worktreeRoot = fixture.rootURL.appendingPathComponent("bound-export-worktree", isDirectory: true)
            for root in [logicalRoot, worktreeRoot] {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            }
            let logicalRootRecord = try await WorkspaceRootLoadTestSupport.loadRootMatchingCurrentFileSystemSettings(
                in: context.window,
                path: logicalRoot.path
            )
            let sessionID = UUID()
            let workspaceIndex = try XCTUnwrap(workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
            let tabIndex = try XCTUnwrap(
                workspaceManager.workspaces[workspaceIndex].composeTabs.firstIndex { $0.id == context.tabID }
            )
            workspaceManager.workspaces[workspaceIndex].repoPaths.append(logicalRoot.path)
            workspaceManager.workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = sessionID

            let binding = Self.worktreeBinding(logicalRoot: logicalRoot, worktreeRoot: worktreeRoot)
            let server = context.window.mcpServer
            let previousProvider = server.agentWorktreeBindingStateProvider
            let previousResolver = server.agentWorktreeBindingStateResolver
            server.agentWorktreeBindingStateProvider = { _, _ in .hydrated([binding]) }
            server.agentWorktreeBindingStateResolver = { _, _ in .hydrated([binding]) }
            addTeardownBlock { @MainActor in
                server.agentWorktreeBindingStateProvider = previousProvider
                server.agentWorktreeBindingStateResolver = previousResolver
            }

            try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
            let visibleRootPaths = await context.window.workspaceFileContextStore
                .rootRefs(scope: .visibleWorkspace)
                .map(\.standardizedFullPath)
            XCTAssertEqual(
                Set(visibleRootPaths),
                Set([context.rootURL.path, logicalRoot.path].map { StandardizedPath.absolute($0) }),
                "Both canonical roots must be visible before exporting"
            )
            return BoundWorktreeExportFixture(
                logicalRoot: logicalRoot,
                worktreeRoot: worktreeRoot,
                logicalRootID: logicalRootRecord.id,
                sessionID: sessionID,
                store: context.window.workspaceFileContextStore
            )
        }

        private static func assertPromptExportDelayedWatchdogCompletion(
            toolName: String,
            timeoutMode: String? = nil,
            completionInstant: Duration,
            expectsTimeout: Bool
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let endpoint = try fixture.endpointA()
                let connectionID = endpoint.connectionID
                let domainHost = AppDomainRuntimeComposition.shared.runtime.domainHost
                let clock = MCPExportWatchdogManualClock()
                let watchdogInstallationGate = MCPExecutionIgnoringCancellationGate()
                let providerGate = MCPExecutionIgnoringCancellationGate()
                let watchdogInstallationEntered = MCPExecutionOneShotSignal<Void>()
                let providerEntered = MCPExecutionOneShotSignal<Void>()
                let hostCompleted = MCPExecutionOneShotSignal<Duration>()
                let scenario = expectsTimeout ? "post-deadline" : "pre-deadline"
                let timeoutModeLabel = timeoutMode ?? "ordinary"
                let operationID = "delayed-watchdog-\(timeoutModeLabel)-\(scenario)-\(toolName)-\(UUID().uuidString)"
                let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                let initialHostActiveInvocationCount = await domainHost.snapshot().activeInvocationCount
                var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                var pendingError: Error?

                @MainActor
                func cleanup() async throws {
                    await providerGate.release()
                    await watchdogInstallationGate.release()
                    if let responseTask {
                        responseTask.cancel()
                        _ = try? await responseTask.value
                    }
                    await manager.debugSetAfterPromptExportProviderEntryForTesting(nil)
                    await manager.debugSetAfterPromptExportHostCompletionForTesting(nil)
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: connectionID,
                        identity: nil
                    )
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                }

                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    await manager.debugSetAfterPromptExportProviderEntryForTesting {
                        hookedConnectionID,
                        hookedToolName in
                        guard hookedConnectionID == connectionID,
                              hookedToolName == toolName
                        else { return }
                        watchdogInstallationEntered.signal(())
                        await watchdogInstallationGate.enterAndWait()
                    }
                    await manager.debugSetAfterPromptExportHostCompletionForTesting {
                        hookedConnectionID,
                        hookedToolName,
                        instant in
                        guard hookedConnectionID == connectionID,
                              hookedToolName == toolName
                        else { return }
                        hostCompleted.signal(instant)
                    }
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .beforeDurableWrite else { return }
                        providerEntered.signal(())
                        await providerGate.enterAndWait()
                    }
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                    var callArguments: [String: Any] = [
                        "op": "export",
                        "path": exportURL.path,
                        "operation_id": operationID,
                        "_rawJSON": true
                    ]
                    if let timeoutMode {
                        callArguments[MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey] = [
                            "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                            "timeout_mode": timeoutMode
                        ]
                    }
                    let activeResponseTask = Task {
                        try await endpoint.callTool(
                            name: toolName,
                            arguments: callArguments
                        )
                    }
                    responseTask = activeResponseTask
                    await watchdogInstallationEntered.wait()
                    await providerEntered.wait()
                    let preCompletionSleeperCount = await clock.sleeperCount()
                    XCTAssertEqual(preCompletionSleeperCount, 0)

                    try await clock.advanceWithoutSleepers(by: completionInstant)
                    await providerGate.release()
                    let recordedCompletionInstant = await hostCompleted.wait()
                    XCTAssertEqual(recordedCompletionInstant, completionInstant)

                    let watchdogInstallationInstant = MCPTimeoutPolicy.promptExportExecutionDeadline
                        + .nanoseconds(1)
                    if completionInstant < watchdogInstallationInstant {
                        try await clock.advanceWithoutSleepers(
                            by: watchdogInstallationInstant - completionInstant
                        )
                    }
                    XCTAssertEqual(clock.currentTime(), watchdogInstallationInstant)
                    await watchdogInstallationGate.release()

                    let response = try await activeResponseTask.value
                    responseTask = nil
                    if expectsTimeout {
                        let payload = try Self.toolResultObject(response)
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                        XCTAssertEqual(payload["settlement"] as? String, "success")
                        XCTAssertEqual(payload["mutation_state"] as? String, "applied")
                        XCTAssertEqual(payload["retryable"] as? Bool, false)
                        XCTAssertEqual(payload["operation_id"] as? String, operationID)
                        XCTAssertEqual(payload["tool"] as? String, toolName)
                    } else {
                        XCTAssertFalse(response.rawJSON.contains("\"isError\":true"), response.rawJSON)
                        XCTAssertFalse(response.rawJSON.contains("tool_execution_timeout"), response.rawJSON)
                    }
                    XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
                    let record = try await Self.journalRecord(operationID: operationID)
                    XCTAssertEqual(record.toolName, toolName)
                    XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.applied.rawValue)
                    let hostActiveInvocationCount = await domainHost.snapshot().activeInvocationCount
                    XCTAssertEqual(hostActiveInvocationCount, initialHostActiveInvocationCount)
                    let finalSleeperCount = await clock.sleeperCount()
                    XCTAssertEqual(finalSleeperCount, 0)
                } catch {
                    pendingError = error
                }
                do {
                    try await cleanup()
                } catch {
                    if pendingError == nil {
                        pendingError = error
                    }
                }
                if let pendingError {
                    throw pendingError
                }
            }
        }

        private static func journalRecord(operationID: String) async throws -> DomainMutationJournalRecord {
            let snapshot = try await AppDomainRuntimeComposition.shared.runtime.mutationJournal.snapshot()
            return try XCTUnwrap(
                snapshot.recordSnapshots.last { $0.operationID == operationID },
                "Missing mutation journal record for \(operationID)"
            )
        }

        private static func waitForJournalStatus(
            _ status: DomainMutationJournalStatus,
            operationID: String
        ) async -> Bool {
            await waitUntil {
                guard let record = try? await journalRecord(operationID: operationID) else { return false }
                return record.status.rawValue == status.rawValue
            }
        }

        private static let activationReason = "MCPToolExecutionWatchdogIntegrationTests"

        private static func activateWorkspace(for context: PersistentMCPTestContext) async throws {
            try await MCPWindowTestSupport.activateWorkspace(context, reason: activationReason)
        }

        private static func waitUntil(
            timeout: Duration = .seconds(10),
            condition: () async -> Bool
        ) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while clock.now < deadline {
                if await condition() {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return await condition()
        }

        /// An `apply_edits` call on window A, held after it reserves its path and before it commits while
        /// ignoring cancellation, with the watchdog on a manual clock that has registered the edit's deadline.
        struct HeldEdit {
            let clock: MCPExportWatchdogManualClock
            let commitGate: MCPExecutionIgnoringCancellationGate
            let fileService: FileSystemService
            let operationID: String
            let originalText: String
            let editTask: Task<PersistentMCPTestRPCResponse, Error>

            func finish(manager: ServerNetworkManager) async {
                await commitGate.release()
                _ = try? await editTask.value
                await fileService.setMutationWillCommitHandlerForTesting(nil)
                await manager.debugResetToolExecutionWatchdogEnvironment()
            }
        }

        private static func startHeldEdit(_ fixture: PersistentMCPTestFixture) async throws -> HeldEdit {
            let endpoint = try fixture.endpointA()
            let context = fixture.contextA
            let clock = MCPExportWatchdogManualClock()
            let commitGate = MCPExecutionIgnoringCancellationGate()
            let operationID = "held-edit-\(UUID().uuidString)"
            let originalText = try String(contentsOf: context.fileURL, encoding: .utf8)
            let rootFileService = await context.window.workspaceFileContextStore
                .fileSystemServiceForTesting(rootID: context.rootID)
            let fileService = try XCTUnwrap(rootFileService)
            try await prepareProtectedExportFixture(fixture, endpoint: endpoint)
            await fixture.networkManager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
            await fileService.setMutationWillCommitHandlerForTesting { _ in
                await commitGate.enterAndWait()
            }
            let editTask = Task {
                try await endpoint.callTool(
                    name: MCPWindowToolName.applyEdits,
                    arguments: [
                        "path": context.fileURL.path,
                        "rewrite": "late content\n",
                        "operation_id": operationID,
                        "_rawJSON": true
                    ]
                )
            }
            let held = HeldEdit(
                clock: clock,
                commitGate: commitGate,
                fileService: fileService,
                operationID: operationID,
                originalText: originalText,
                editTask: editTask
            )
            do {
                try await commitGate.waitUntilEntered(count: 1)
                try await clock.waitForSleeper(expected: MCPTimeoutPolicy.applyEditsExecutionDeadline)
            } catch {
                await held.finish(manager: fixture.networkManager)
                throw error
            }
            return held
        }

        @MainActor
        final class WatchedPrompts {
            var values: [String] = []
        }

        /// Edits the active tab and returns whether a watcher saw the edit. The watcher subscribes after the
        /// connection's own subscriptions, so by the time it sees the edit, any mirror still attached to the
        /// tab has handled it too.
        @MainActor
        private static func editActiveTabAndWaitForItsMirrors(
            manager: WorkspaceManagerViewModel,
            editor: PromptViewModel,
            tabID: UUID,
            text: String
        ) async -> Bool {
            let watchedPrompts = WatchedPrompts()
            let watch = manager.composeTabSnapshotPublisher(for: tabID)
                .receive(on: RunLoop.main)
                .sink { snapshot in
                    Task { @MainActor in watchedPrompts.values.append(snapshot.promptText) }
                }
            defer { watch.cancel() }
            editor.promptText = text
            manager.publishActiveComposeTabSnapshot(commitToMemory: true, touchModified: false)
            return await waitUntil { watchedPrompts.values.contains(text) }
        }

        /// A second connection bound to window A's tab, as an Agent Mode run's connection is.
        private static func makeAgentRunEndpoint(
            _ fixture: PersistentMCPTestFixture,
            label: String
        ) async throws -> PersistentMCPTestEndpoint {
            let clientName = "\(label)-\(UUID().uuidString)"
            await fixture.networkManager.installClientConnectionPolicy(
                for: clientName,
                windowID: fixture.contextA.window.windowID,
                restrictedTools: [],
                tabID: fixture.contextA.tabID,
                runID: UUID(),
                additionalTools: [],
                purpose: .agentModeRun
            )
            let endpoint = try await PersistentMCPTestEndpoint.make(
                label: label,
                networkManager: fixture.networkManager,
                clientName: clientName,
                requiredToolNames: [MCPWindowToolName.manageSelection, MCPWindowToolName.applyEdits]
            )
            await fixture.networkManager.debugSetDomainPeerIdentityForTesting(
                connectionID: endpoint.connectionID,
                identity: .verified(processID: Int(getpid()), fingerprint: "test:verified:\(label)")
            )
            return endpoint
        }

        private static func cleanupEndpoint(
            _ endpoint: PersistentMCPTestEndpoint,
            manager: ServerNetworkManager
        ) async {
            endpoint.client.close()
            await endpoint.connectionManager.stop()
            await manager.debugRemoveConnection(endpoint.connectionID)
            await manager.debugClearPersistedRoutingState(for: endpoint.clientName)
        }

        private static func toolResultText(_ response: PersistentMCPTestRPCResponse) throws -> String {
            let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            return content.compactMap { $0["text"] as? String }.joined()
        }

        private static func toolResultObject(_ response: PersistentMCPTestRPCResponse) throws -> [String: Any] {
            let text = try toolResultText(response)
            let data = try XCTUnwrap(text.data(using: .utf8))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        private static func assertExportReportsWrittenFile(
            _ object: [String: Any],
            promptExportsDirectory: String,
            contains expectedMarker: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws -> String {
            let exportPath = try XCTUnwrap(object["oracle_export_path"] as? String, file: file, line: line)
            let instruction = try XCTUnwrap(object["oracle_export_instruction"] as? String, file: file, line: line)
            let instructionPath = try XCTUnwrap(Self.exportPath(inInstruction: instruction), file: file, line: line)
            XCTAssertEqual(instructionPath, exportPath, file: file, line: line)
            let parentDirectory = URL(fileURLWithPath: exportPath).deletingLastPathComponent().standardizedFileURL.path
            XCTAssertEqual(
                parentDirectory,
                URL(fileURLWithPath: promptExportsDirectory).standardizedFileURL.path,
                file: file,
                line: line
            )
            let content = try String(contentsOfFile: exportPath, encoding: .utf8)
            XCTAssertTrue(
                content.contains(expectedMarker),
                "\(exportPath) does not contain the expected answer",
                file: file,
                line: line
            )
            return exportPath
        }

        private static func exportPath(inInstruction instruction: String) -> String? {
            guard let open = instruction.firstIndex(of: "{"),
                  let close = instruction.lastIndex(of: "}"),
                  open < close,
                  let data = String(instruction[open ... close]).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return object["path"] as? String
        }

        private static func assertSocketClosed(
            _ task: Task<PersistentMCPTestRPCResponse, Error>,
            request: String = "request"
        ) async {
            do {
                _ = try await task.value
                XCTFail("Expected socket closure for \(request)")
            } catch PersistentMCPTestSocketClient.ClientError.closed {
                // Expected.
            } catch {
                XCTFail("Expected socket closure for \(request), got \(error)")
            }
        }

        private static func watchdogTerminalError(
            from response: PersistentMCPTestRPCResponse
        ) throws -> [String: Any] {
            let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id)
            return try XCTUnwrap(object["error"] as? [String: Any])
        }

        private static func fillSocketSendBuffer(fd: Int32) throws -> Int {
            let filler = [UInt8](repeating: UInt8(ascii: "x"), count: 4 * 1024)
            var totalWritten = 0
            while true {
                let written = filler.withUnsafeBytes { bytes in
                    Darwin.write(fd, bytes.baseAddress, bytes.count)
                }
                if written > 0 {
                    totalWritten += written
                    continue
                }
                if written < 0, errno == EINTR {
                    continue
                }
                if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    return totalWritten
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        private static func drainBytes(count: Int, from fd: Int32) throws {
            var remaining = count
            var buffer = [UInt8](repeating: 0, count: 4 * 1024)
            while remaining > 0 {
                let byteCount = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress, min(bytes.count, remaining))
                }
                if byteCount < 0, errno == EINTR {
                    continue
                }
                guard byteCount > 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                remaining -= byteCount
            }
        }

        private static func readBytesUntilEOF(from fd: Int32) throws -> Data {
            var received = Data()
            for _ in 0 ..< 10 {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
                let pollResult = Darwin.poll(&descriptor, 1, 100)
                if pollResult < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard pollResult > 0 else { continue }

                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                let byteCount = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress, bytes.count)
                }
                if byteCount < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if byteCount == 0 {
                    return received
                }
                received.append(contentsOf: buffer.prefix(byteCount))
            }
            throw NSError(
                domain: "MCPExportWatchdogIntegrationTests",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Expected socket EOF after fail-closed partial write."]
            )
        }

        private static func readJSONLines(from fd: Int32, expectedCount: Int) throws -> [Data] {
            var pending = Data()
            var frames: [Data] = []
            for _ in 0 ..< 10 where frames.count < expectedCount {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let pollResult = Darwin.poll(&descriptor, 1, 100)
                if pollResult < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard pollResult > 0 else { continue }

                var buffer = [UInt8](repeating: 0, count: 4 * 1024)
                let byteCount = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress, bytes.count)
                }
                if byteCount < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard byteCount > 0 else { break }
                pending.append(contentsOf: buffer.prefix(byteCount))
                while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                    frames.append(Data(pending[..<newline]))
                    pending.removeSubrange(...newline)
                }
            }
            guard frames.count == expectedCount else {
                throw NSError(
                    domain: "MCPExportWatchdogIntegrationTests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Expected \(expectedCount) JSON line(s), received \(frames.count)."]
                )
            }
            return frames
        }
    }

    private final class MCPResponseDeliveryManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: Duration = .zero
        private var writtenByteCount = 0

        func value() -> Duration {
            lock.withLock { now }
        }

        func recordProgress(bytesWritten: Int, advancingTo instant: Duration) {
            lock.withLock {
                writtenByteCount += bytesWritten
                now = max(now, instant)
            }
        }

        func progressBytes() -> Int {
            lock.withLock { writtenByteCount }
        }

        func advance(to instant: Duration) {
            lock.withLock { now = max(now, instant) }
        }
    }

    private final class MCPExecutionTraceRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [MCPToolExecutionTraceEvent] = []

        func append(_ event: MCPToolExecutionTraceEvent) {
            lock.lock()
            events.append(event)
            lock.unlock()
        }

        func snapshot() -> [MCPToolExecutionTraceEvent] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
    }

    private actor MCPPromptExportPhaseProbe {
        private var count = 0

        func recordEntry() {
            count += 1
        }

        func entryCount() -> Int {
            count
        }

        func recordEntryAndReturnCount() -> Int {
            count += 1
            return count
        }
    }

    private final class MCPExecutionOneShotSignal<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value?
        private var waiter: CheckedContinuation<Value, Never>?

        func signal(_ value: Value) {
            lock.lock()
            precondition(self.value == nil, "Execution signal fired more than once")
            self.value = value
            let waiter = waiter
            self.waiter = nil
            lock.unlock()
            waiter?.resume(returning: value)
        }

        func wait() async -> Value {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let value {
                    lock.unlock()
                    continuation.resume(returning: value)
                    return
                }
                precondition(waiter == nil, "Execution signal has multiple waiters")
                waiter = continuation
                lock.unlock()
            }
        }
    }

    private actor MCPToolEventObserverProbe {
        private var called = 0
        private var completed = 0

        func recordCalled() {
            called += 1
        }

        func recordCompleted() {
            completed += 1
        }

        func calledCount() -> Int {
            called
        }

        func completedCount() -> Int {
            completed
        }
    }

    actor MCPExecutionIgnoringCancellationGate {
        private static let synchronizationTimeout: Duration = .seconds(10)

        private var count = 0
        private var released = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            count += 1
            guard !released else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func waitUntilEntered(
            count expected: Int,
            timeout: Duration = synchronizationTimeout
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while count < expected {
                try Task.checkCancellation()
                guard clock.now < deadline else {
                    throw MCPExecutionWatchdogIntegrationFixtureError.gateDidNotEnter(
                        expected: expected,
                        actual: count
                    )
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func enteredCount() -> Int {
            count
        }

        func release() {
            released = true
            releaseWaiters.forEach { $0.resume() }
            releaseWaiters.removeAll()
        }
    }

    private enum MCPExecutionWatchdogIntegrationFixtureError: Error {
        case cooperativeGateCancellationNotObserved
        case cooperativeGateDidNotEnter
        case gateDidNotEnter(expected: Int, actual: Int)
    }

    actor ExecutionWatchdogSchedulingGate {
        private let blockedPoint: MCPToolExecutionWatchdogSchedulingPoint
        private var isOpen = false
        private var producedPoints: [MCPToolExecutionWatchdogSchedulingPoint] = []
        private var productionWaiters: [(
            MCPToolExecutionWatchdogSchedulingPoint,
            CheckedContinuation<Void, Never>
        )] = []
        private var consumptionPauseWaiters: [CheckedContinuation<Void, Never>] = []
        private var blockedContinuations: [CheckedContinuation<Void, Never>] = []

        init(blocking blockedPoint: MCPToolExecutionWatchdogSchedulingPoint) {
            self.blockedPoint = blockedPoint
        }

        func eventDidProduce(_ point: MCPToolExecutionWatchdogSchedulingPoint) {
            producedPoints.append(point)
            let ready = productionWaiters.filter { $0.0 == point }
            productionWaiters.removeAll { $0.0 == point }
            ready.forEach { $0.1.resume() }
        }

        func waitUntilProduced(_ point: MCPToolExecutionWatchdogSchedulingPoint) async {
            if producedPoints.contains(point) {
                return
            }
            await withCheckedContinuation { continuation in
                productionWaiters.append((point, continuation))
            }
        }

        func beforeEventConsumption(_ point: MCPToolExecutionWatchdogSchedulingPoint) async {
            guard point == blockedPoint, !isOpen else { return }
            let waiters = consumptionPauseWaiters
            consumptionPauseWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { continuation in
                blockedContinuations.append(continuation)
            }
        }

        func waitUntilConsumptionPaused() async {
            if !blockedContinuations.isEmpty {
                return
            }
            await withCheckedContinuation { continuation in
                consumptionPauseWaiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let continuations = blockedContinuations
            blockedContinuations.removeAll()
            continuations.forEach { $0.resume() }
        }

        func pendingTaskCount() -> Int {
            blockedContinuations.count + productionWaiters.count + consumptionPauseWaiters.count
        }
    }

    private final class ProtectedMutationSettlementProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var settlements: [DomainProtectedMutationSettlement] = []

        func record(_ settlement: DomainProtectedMutationSettlement) {
            lock.lock()
            settlements.append(settlement)
            lock.unlock()
        }

        func snapshot() -> [DomainProtectedMutationSettlement] {
            lock.lock()
            defer { lock.unlock() }
            return settlements
        }
    }

    /// What a stand-in provider saw when it tried to begin its commit through the call's arbiter.
    private final class CommitBeginProbe: @unchecked Sendable {
        enum Outcome: Equatable {
            case began
            case revoked
            case noArbiter
        }

        private let lock = NSLock()
        private var recorded: Outcome?

        var outcome: Outcome? {
            lock.withLock { recorded }
        }

        func record(_ outcome: Outcome) {
            lock.withLock { recorded = outcome }
        }
    }

    private final class ProtectedMutationBindingInvocationProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var invoked = false

        var wasInvoked: Bool {
            lock.lock()
            defer { lock.unlock() }
            return invoked
        }

        func recordInvocation() {
            lock.lock()
            invoked = true
            lock.unlock()
        }
    }

    private actor ExportPhaseSignal {
        private var marked = false
        func mark() {
            marked = true
        }

        func isMarked() -> Bool {
            marked
        }
    }

    private final class ExportHandlerPhaseRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshots: [MCPToolExecutionHandlerPhaseSnapshot] = []
        func append(_ snapshot: MCPToolExecutionHandlerPhaseSnapshot) {
            lock.withLock { snapshots.append(snapshot) }
        }

        func trace() -> [String] {
            lock.withLock { snapshots.map { "\($0.phase.rawValue):\($0.transition.rawValue)" } }
        }
    }

    actor MCPSharedServerTestLease {
        struct Ownership {}
        static let shared = MCPSharedServerTestLease()
        private var occupied = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func withLease<T>(_ operation: (Ownership) async throws -> T) async throws -> T {
            if occupied {
                await withCheckedContinuation { waiters.append($0) }
            }
            occupied = true
            let baseline = await ServerNetworkManager.shared.debugTransportState()
            defer {
                if let next = waiters.first {
                    waiters.removeFirst()
                    next.resume()
                } else {
                    occupied = false
                }
            }
            let result: Result<T, Error>
            do { result = try await .success(operation(Ownership())) } catch { result = .failure(error) }
            let manager = ServerNetworkManager.shared
            let observed = await manager.debugTransportState()
            if baseline.isRunning {
                if !observed.isRunning {
                    await manager.start()
                }
                await manager.setEnabled(baseline.isEnabled)
            } else {
                if observed.isRunning {
                    await manager.stop()
                }
                await manager.setEnabled(baseline.isEnabled)
            }
            return try result.get()
        }
    }

    @MainActor
    final class PersistentMCPTestFixture {
        let networkManager = ServerNetworkManager.shared
        let rootURL: URL
        let contextA: PersistentMCPTestContext
        let contextB: PersistentMCPTestContext
        private var primaryPersistentMCPTestEndpoint: PersistentMCPTestEndpoint?
        private var cleanedUp = false

        private init(
            rootURL: URL,
            contextA: PersistentMCPTestContext,
            contextB: PersistentMCPTestContext
        ) {
            self.rootURL = rootURL
            self.contextA = contextA
            self.contextB = contextB
        }

        static func make(
            lease: MCPSharedServerTestLease.Ownership,
            domainRuntime: MCPDomainRuntime? = nil,
            contextBuilderProviderFactory: ContextBuilderAgentViewModel.ProviderFactory? = nil
        ) async throws -> PersistentMCPTestFixture {
            _ = lease
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()

            let rootURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("PersistentMCPDistinctConnectionConcurrencyTests", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let windowA = switch (domainRuntime, contextBuilderProviderFactory) {
            case let (domainRuntime?, providerFactory?):
                WindowState(domainRuntime: domainRuntime, contextBuilderProviderFactory: providerFactory)
            case let (domainRuntime?, nil):
                WindowState(domainRuntime: domainRuntime)
            case let (nil, providerFactory?):
                WindowState(contextBuilderProviderFactory: providerFactory)
            case (nil, nil):
                WindowState()
            }
            let windowB = if let domainRuntime {
                WindowState(domainRuntime: domainRuntime)
            } else {
                WindowState()
            }
            WindowStatesManager.shared.registerWindowState(windowA)
            WindowStatesManager.shared.registerWindowState(windowB)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            await windowA.workspaceManager.awaitInitialized()
            await windowB.workspaceManager.awaitInitialized()

            var contextA: PersistentMCPTestContext?
            var contextB: PersistentMCPTestContext?
            var constructedFixture: PersistentMCPTestFixture?
            do {
                contextA = try await makeContext(
                    rootURL: rootURL.appendingPathComponent("context-a", isDirectory: true),
                    fileName: "DistinctConnectionA.swift",
                    sentinel: "let distinctMCPConnectionSentinelA = \"sentinel-a\"",
                    tabID: UUID(),
                    window: windowA,
                    label: "A"
                )
                contextB = try await makeContext(
                    rootURL: rootURL.appendingPathComponent("context-b", isDirectory: true),
                    fileName: "DistinctConnectionB.swift",
                    sentinel: "let distinctMCPConnectionSentinelB = \"sentinel-b\"",
                    tabID: UUID(),
                    window: windowB,
                    label: "B"
                )
                try await ensureRequiredCatalogAndEnableTransport(
                    contexts: [XCTUnwrap(contextA), XCTUnwrap(contextB)]
                )
                let fixture = try PersistentMCPTestFixture(
                    rootURL: rootURL,
                    contextA: XCTUnwrap(contextA),
                    contextB: XCTUnwrap(contextB)
                )
                constructedFixture = fixture
                fixture.primaryPersistentMCPTestEndpoint = try await PersistentMCPTestEndpoint.make(
                    label: "a",
                    networkManager: fixture.networkManager
                )
                return fixture
            } catch {
                if let constructedFixture {
                    await constructedFixture.cleanup()
                } else {
                    if let contextB {
                        await cleanupContext(contextB)
                    }
                    if let contextA {
                        await cleanupContext(contextA)
                    }
                    WindowStatesManager.shared.unregisterWindowState(windowB)
                    WindowStatesManager.shared.unregisterWindowState(windowA)
                    try? FileManager.default.removeItem(at: rootURL)
                }
                throw error
            }
        }

        func endpointA() throws -> PersistentMCPTestEndpoint {
            try XCTUnwrap(primaryPersistentMCPTestEndpoint)
        }

        func cleanup() async {
            guard !cleanedUp else { return }
            cleanedUp = true
            for endpoint in [primaryPersistentMCPTestEndpoint].compactMap(\.self) {
                endpoint.client.close()
                await endpoint.connectionManager.stop()
                await networkManager.debugRemoveConnection(endpoint.connectionID)
                await networkManager.clearClientConnectionPolicy(for: endpoint.clientName)
                await networkManager.debugClearPersistedRoutingState(for: endpoint.clientName)
                contextA.window.mcpServer.removeTabContext(
                    forConnectionID: endpoint.connectionID,
                    clientName: endpoint.clientName,
                    windowID: nil,
                    runID: nil
                )
                contextB.window.mcpServer.removeTabContext(
                    forConnectionID: endpoint.connectionID,
                    clientName: endpoint.clientName,
                    windowID: nil,
                    runID: nil
                )
            }
            await contextB.window.tearDown()
            await contextA.window.tearDown()
            await contextA.window.mcpServer.shutdownListener()
            await AppDomainRuntimeComposition.shared.unregister(contextB.catalogService)
            await AppDomainRuntimeComposition.shared.unregister(contextA.catalogService)
            await contextB.window.workspaceFilesViewModel.stopFileWatchers()
            await contextA.window.workspaceFilesViewModel.stopFileWatchers()
            contextB.window.workspaceManager.workspaces.removeAll { $0.id == contextB.workspaceID }
            contextA.window.workspaceManager.workspaces.removeAll { $0.id == contextA.workspaceID }
            WindowStatesManager.shared.unregisterWindowState(contextB.window)
            WindowStatesManager.shared.unregisterWindowState(contextA.window)
            try? FileManager.default.removeItem(at: rootURL)
        }

        func assertCleanedUp() async throws {
            for endpoint in try [endpointA()] {
                let hasInFlightCalls = await networkManager.hasInFlightCalls(for: endpoint.connectionID)
                let selectedWindow = await networkManager.selectedWindow(for: endpoint.connectionID)
                XCTAssertFalse(hasInFlightCalls)
                XCTAssertNil(selectedWindow)
                let policy = await networkManager.debugConnectionPolicyState(for: endpoint.connectionID)
                XCTAssertTrue(policy.restrictedTools.isEmpty)
                XCTAssertTrue(policy.additionalTools.isEmpty)
                XCTAssertEqual(policy.purpose, .unknown)
                XCTAssertNil(policy.windowID)
                let pendingPolicies = await networkManager.debugPendingPolicySnapshot(for: endpoint.clientName)
                XCTAssertTrue(pendingPolicies.isEmpty)
                XCTAssertEqual(contextA.window.mcpServer.connectionBindingSnapshot(forConnection: endpoint.connectionID).bindingKind, .unbound)
                XCTAssertEqual(contextB.window.mcpServer.connectionBindingSnapshot(forConnection: endpoint.connectionID).bindingKind, .unbound)
                do {
                    _ = try await endpoint.client.request(method: "tools/list", params: [:])
                    XCTFail("closed socket unexpectedly accepted a request")
                } catch PersistentMCPTestSocketClient.ClientError.closed {
                    // Expected.
                } catch {
                    XCTFail("closed socket failed with unexpected error: \(error)")
                }
            }
        }

        private static func makeContext(
            rootURL: URL,
            fileName: String,
            sentinel: String,
            tabID: UUID,
            window: WindowState,
            label: String
        ) async throws -> PersistentMCPTestContext {
            let sourceDirectory = rootURL.appendingPathComponent("Sources", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
            let fileURL = sourceDirectory.appendingPathComponent(fileName)
            try "\(sentinel)\n".write(to: fileURL, atomically: true, encoding: .utf8)
            var configuredWorkspace = WorkspaceModel(
                name: "Distinct MCP Connection \(label)",
                repoPaths: [rootURL.path]
            )
            configuredWorkspace.isEphemeral = true
            configuredWorkspace.composeTabs = [
                ComposeTabState(id: tabID, name: "Distinct MCP Connection \(label)")
            ]
            configuredWorkspace.activeComposeTabID = tabID
            window.workspaceManager.workspaces.append(configuredWorkspace)
            let rootRecord = try await WorkspaceRootLoadTestSupport.loadRootMatchingCurrentFileSystemSettings(
                in: window,
                path: rootURL.path
            )
            let exactHit = await WorkspaceReadableFileService(store: window.workspaceFileContextStore)
                .resolveExactAbsoluteWorkspaceCatalogHit(fileURL.path, rootScope: .visibleWorkspace)
            guard exactHit?.standardizedFullPath == fileURL.path else {
                throw ClientFixtureError.exactAbsoluteCatalogMiss
            }
            let catalogService = window.mcpServer.windowMCPToolCatalogService
            try await AppDomainRuntimeComposition.shared.register(catalogService)
            return PersistentMCPTestContext(
                rootURL: rootURL,
                fileURL: fileURL,
                rootID: rootRecord.id,
                window: window,
                workspaceID: configuredWorkspace.id,
                tabID: tabID,
                sentinel: sentinel,
                catalogService: catalogService
            )
        }

        private static func ensureRequiredCatalogAndEnableTransport(
            contexts: [PersistentMCPTestContext]
        ) async throws {
            let snapshot = await AppDomainRuntimeComposition.shared.catalogSnapshot()
            let globalsReady = MCPGlobalToolName.orderedToolNames.allSatisfy { toolName in
                snapshot.activeScopesByToolName[toolName]?.contains(.application) == true
            }
            let windowsReady = contexts.allSatisfy { context in
                let scope = MCPDomainToolRegistrationScope.window(id: context.window.windowID)
                return MCPAppToolGroup.orderedToolNames.allSatisfy { toolName in
                    snapshot.activeScopesByToolName[toolName]?.contains(scope) == true
                }
            }
            guard globalsReady, windowsReady else {
                throw ClientFixtureError.routingServiceUnavailable
            }

            // Direct socketpair requests require advertisement even after an earlier
            // fixture performed full shutdown. The enclosing shared-server lease records
            // and restores the inherited transport state; this fixture never owns global
            // registration handles.
            await ServerNetworkManager.shared.setEnabled(true)
        }

        func registerDomainWorkspace(_ context: PersistentMCPTestContext) async throws {
            let workspace = try XCTUnwrap(
                context.window.workspaceManager.workspaces.first { $0.id == context.workspaceID }
            )
            try await registerDomainWorkspace(
                workspace,
                rootURL: context.rootURL,
                windowID: context.window.windowID
            )
        }

        func registerDomainWorkspace(
            _ workspace: WorkspaceModel,
            rootURL: URL,
            windowID: Int
        ) async throws {
            let client = DomainWorkspaceAuthorityClient(
                store: AppDomainRuntimeComposition.shared.runtime.workspaceStore,
                windowID: windowID
            )
            _ = try await client.registerForRead(
                workspace,
                fileURL: rootURL.appendingPathComponent("fixture.repoprompt-workspace")
            )
        }

        private static func cleanupContext(_ context: PersistentMCPTestContext) async {
            await AppDomainRuntimeComposition.shared.unregister(context.catalogService)
            await context.window.workspaceFilesViewModel.stopFileWatchers()
            context.window.workspaceManager.workspaces.removeAll { $0.id == context.workspaceID }
            try? FileManager.default.removeItem(at: context.rootURL)
        }
    }

    @MainActor
    final class PersistentMCPTestContext {
        let rootURL: URL
        let fileURL: URL
        let rootID: UUID
        let window: WindowState
        let workspaceID: UUID
        let tabID: UUID
        let sentinel: String
        let catalogService: MCPAppToolCatalogRegistration

        init(
            rootURL: URL,
            fileURL: URL,
            rootID: UUID,
            window: WindowState,
            workspaceID: UUID,
            tabID: UUID,
            sentinel: String,
            catalogService: MCPAppToolCatalogRegistration
        ) {
            self.rootURL = rootURL
            self.fileURL = fileURL
            self.rootID = rootID
            self.window = window
            self.workspaceID = workspaceID
            self.tabID = tabID
            self.sentinel = sentinel
            self.catalogService = catalogService
        }
    }

    final class PersistentMCPTestEndpoint: @unchecked Sendable {
        let connectionID: UUID
        let clientName: String
        let client: PersistentMCPTestSocketClient
        let connectionManager: BootstrapSocketConnectionManager

        private init(
            connectionID: UUID,
            clientName: String,
            client: PersistentMCPTestSocketClient,
            connectionManager: BootstrapSocketConnectionManager
        ) {
            self.connectionID = connectionID
            self.clientName = clientName
            self.client = client
            self.connectionManager = connectionManager
        }

        static func make(
            label: String,
            networkManager: ServerNetworkManager,
            clientName overrideClientName: String? = nil,
            requiredToolNames: Set<String> = [
                MCPWindowToolName.readFile,
                MCPWindowToolName.search,
                "bind_context"
            ]
        ) async throws -> PersistentMCPTestEndpoint {
            let connectionID = UUID()
            let sessionToken = "persistent-mcp-distinct-\(label)-\(UUID().uuidString)"
            let clientName = overrideClientName ?? "persistent-mcp-distinct-\(label)-\(UUID().uuidString)"
            await networkManager.debugClearPersistedRoutingState(for: clientName)
            var socketFDs = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &socketFDs) == 0 else {
                throw PersistentMCPTestSocketClient.ClientError.posix(operation: "socketpair", code: errno)
            }
            var noSigPipe: Int32 = 1
            guard Darwin.setsockopt(
                socketFDs[0],
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout.size(ofValue: noSigPipe))
            ) == 0 else {
                let code = errno
                Darwin.close(socketFDs[0])
                Darwin.close(socketFDs[1])
                throw PersistentMCPTestSocketClient.ClientError.posix(operation: "setsockopt(SO_NOSIGPIPE)", code: code)
            }
            let client = PersistentMCPTestSocketClient(fd: socketFDs[0])
            let manager = try BootstrapSocketConnectionManager(
                connectionID: connectionID,
                sessionToken: sessionToken,
                clientPid: Int(getpid()),
                observedKernelPeerPID: Int(getpid()),
                clientName: clientName,
                purpose: .unknown,
                codeMapsDisabled: false,
                connectedFD: socketFDs[1],
                parentManager: networkManager
            )
            let endpoint = PersistentMCPTestEndpoint(
                connectionID: connectionID,
                clientName: clientName,
                client: client,
                connectionManager: manager
            )
            await networkManager.debugRegisterConnectionForSocketFixture(
                connectionID: connectionID,
                connection: manager,
                clientName: clientName,
                sessionToken: sessionToken,
                bootstrapPeerPID: Int(getpid())
            )
            let startTask = Task {
                try await manager.start { clientInfo in
                    guard clientInfo.name == clientName else { return false }
                    _ = await networkManager.debugApplyPendingPolicy(
                        clientName: clientName,
                        connectionID: connectionID,
                        clientPid: Int(getpid()),
                        bootstrapClientName: clientInfo.name
                    )
                    return true
                }
            }
            do {
                let initialize = try await client.request(
                    method: "initialize",
                    params: [
                        "protocolVersion": "2025-11-25",
                        "capabilities": [:],
                        "clientInfo": [
                            "name": clientName,
                            "version": "persistent-mcp-distinct-connection-concurrency-test"
                        ]
                    ]
                )
                _ = try MCPWindowTestSupport.responseObject(from: initialize)
                try await startTask.value
                try client.sendNotification(method: "notifications/initialized", params: [:])
                let tools = try await client.request(method: "tools/list", params: [:])
                let names = try Set(Self.toolNames(from: tools))
                let missing = requiredToolNames.subtracting(names)
                guard missing.isEmpty else {
                    throw ClientFixtureError.requiredToolsMissing(missing.sorted())
                }
                return endpoint
            } catch {
                startTask.cancel()
                client.close()
                await manager.stop()
                await networkManager.debugRemoveConnection(connectionID)
                await networkManager.debugClearPersistedRoutingState(for: clientName)
                _ = try? await startTask.value
                throw error
            }
        }

        func callTool(
            name: String,
            arguments: [String: Any],
            timeoutSeconds: Int = 10
        ) async throws -> PersistentMCPTestRPCResponse {
            try await client.request(
                method: "tools/call",
                params: [
                    "name": name,
                    "arguments": arguments
                ],
                timeoutSeconds: timeoutSeconds
            )
        }

        private static func toolNames(from response: PersistentMCPTestRPCResponse) throws -> [String] {
            let object = try MCPWindowTestSupport.responseObject(from: response)
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
            return tools.compactMap { $0["name"] as? String }
        }
    }

    struct PersistentMCPTestRPCResponse {
        let id: Int
        let rawJSON: String
    }

    final class PersistentMCPTestSocketClient: @unchecked Sendable {
        enum ClientError: Error {
            case closed
            case duplicateRequestID(Int)
            case invalidResponse
            case posix(operation: String, code: Int32)
            case timedOut(Int)
            case unexpectedResponseID(Int)
        }

        private let writeQueue = DispatchQueue(label: "PersistentMCPDistinctConnectionConcurrencyTests.write")
        private let readQueue = DispatchQueue(label: "PersistentMCPDistinctConnectionConcurrencyTests.read")
        private let stateLock = NSLock()
        private var fd: Int32
        private var nextRequestID = 1
        private struct InterceptingResponse {
            let continuation: CheckedContinuation<String, Error>
            var task: Task<Void, Never>?
        }

        private var pending: [Int: CheckedContinuation<String, Error>] = [:]
        private var timeoutTasks: [Int: Task<Void, Never>] = [:]
        private var responseInterceptors: [Int: @Sendable (String) async throws -> String] = [:]
        private var interceptingResponses: [Int: InterceptingResponse] = [:]
        private var isClosed = false

        init(fd: Int32) {
            self.fd = fd
            readQueue.async { [weak self] in
                self?.readerLoop()
            }
        }

        deinit {
            close()
        }

        func close() {
            close(with: ClientError.closed)
        }

        func nextRequestIDForTesting() -> Int {
            withStateLock { nextRequestID }
        }

        func installResponseInterceptor(
            for requestID: Int,
            interceptor: @escaping @Sendable (String) async throws -> String
        ) {
            withStateLock {
                responseInterceptors[requestID] = interceptor
            }
        }

        func sendNotification(method: String, params: [String: Any]) throws {
            try sendJSON([
                "jsonrpc": "2.0",
                "method": method,
                "params": params
            ])
        }

        func request(method: String, params: [String: Any], timeoutSeconds: Int = 10) async throws -> PersistentMCPTestRPCResponse {
            let id = allocateRequestID()
            let rawJSON = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    var registered = false
                    do {
                        let timeoutTask = Task { [weak self] in
                            do {
                                try await Task.sleep(for: .seconds(timeoutSeconds))
                                guard !Task.isCancelled else { return }
                                self?.failRequest(id: id, error: ClientError.timedOut(id))
                            } catch is CancellationError {
                                return
                            } catch {
                                return
                            }
                        }
                        do {
                            try register(continuation, timeoutTask: timeoutTask, for: id)
                            registered = true
                            try Task.checkCancellation()
                            try sendJSON([
                                "jsonrpc": "2.0",
                                "id": id,
                                "method": method,
                                "params": params
                            ])
                        } catch {
                            timeoutTask.cancel()
                            throw error
                        }
                    } catch {
                        if registered {
                            // Once registered, only the pending map owns the resume; if
                            // failPending finds nothing, close() already resumed it.
                            failPending(id: id, error: error)
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                self.failRequest(id: id, error: CancellationError())
            }
            return PersistentMCPTestRPCResponse(id: id, rawJSON: rawJSON)
        }

        private func allocateRequestID() -> Int {
            withStateLock {
                defer { nextRequestID += 1 }
                return nextRequestID
            }
        }

        private func register(
            _ continuation: CheckedContinuation<String, Error>,
            timeoutTask: Task<Void, Never>,
            for id: Int
        ) throws {
            try withStateLock {
                guard !isClosed, fd >= 0 else { throw ClientError.closed }
                guard pending[id] == nil else { throw ClientError.duplicateRequestID(id) }
                pending[id] = continuation
                timeoutTasks[id] = timeoutTask
            }
        }

        private func sendJSON(_ object: [String: Any]) throws {
            var line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            line.append(0x0A)
            try writeQueue.sync {
                var written = 0
                while written < line.count {
                    let activeFD = withStateLock { isClosed ? -1 : fd }
                    guard activeFD >= 0 else { throw ClientError.closed }
                    let result = line.withUnsafeBytes { bytes in
                        Darwin.write(activeFD, bytes.baseAddress?.advanced(by: written), line.count - written)
                    }
                    if result > 0 {
                        written += result
                        continue
                    }
                    if result < 0, errno == EINTR {
                        continue
                    }
                    throw ClientError.posix(operation: "write", code: errno)
                }
            }
        }

        private func readerLoop() {
            var buffer = Data()
            while true {
                let activeFD = withStateLock { isClosed ? -1 : fd }
                guard activeFD >= 0 else { return }
                var descriptor = pollfd(fd: activeFD, events: Int16(POLLIN), revents: 0)
                let pollResult = Darwin.poll(&descriptor, 1, 100)
                if pollResult == 0 {
                    if withStateLock({ isClosed }) {
                        return
                    }
                    continue
                }
                if pollResult < 0 {
                    if errno == EINTR {
                        continue
                    }
                    if withStateLock({ isClosed }) {
                        return
                    }
                    close(with: ClientError.posix(operation: "poll", code: errno))
                    return
                }
                if descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0,
                   descriptor.revents & Int16(POLLIN) == 0
                {
                    close(with: ClientError.closed)
                    return
                }
                if withStateLock({ isClosed }) {
                    return
                }
                var bytes = [UInt8](repeating: 0, count: 4096)
                let readCount = bytes.withUnsafeMutableBytes { storage in
                    Darwin.read(activeFD, storage.baseAddress, storage.count)
                }
                if readCount > 0 {
                    buffer.append(contentsOf: bytes.prefix(readCount))
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = Data(buffer[..<newline])
                        buffer.removeSubrange(buffer.startIndex ... newline)
                        guard handle(line) else { return }
                    }
                    continue
                }
                if readCount == 0 {
                    close(with: ClientError.closed)
                    return
                }
                if errno == EINTR {
                    continue
                }
                if withStateLock({ isClosed }) {
                    return
                }
                close(with: ClientError.posix(operation: "read", code: errno))
                return
            }
        }

        private func handle(_ line: Data) -> Bool {
            do {
                let object = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                guard let object else { throw ClientError.invalidResponse }
                if let rawID = object["id"] {
                    guard let id = (rawID as? NSNumber)?.intValue else { throw ClientError.invalidResponse }
                    let pendingResponse = takePendingResponse(id: id)
                    guard let continuation = pendingResponse.continuation else {
                        throw ClientError.unexpectedResponseID(id)
                    }
                    guard let rawJSON = String(data: line, encoding: .utf8) else { throw ClientError.invalidResponse }
                    guard let interceptor = pendingResponse.interceptor else {
                        continuation.resume(returning: rawJSON)
                        return true
                    }
                    guard pendingResponse.isIntercepting else {
                        continuation.resume(throwing: ClientError.closed)
                        return false
                    }
                    let task = Task { [weak self] in
                        do {
                            let intercepted = try await interceptor(rawJSON)
                            _ = self?.completeIntercepting(id: id, returning: intercepted)
                        } catch {
                            if self?.failIntercepting(id: id, error: error) == true {
                                self?.close(with: error)
                            }
                        }
                    }
                    installInterceptingTask(id: id, task: task)
                    return true
                }
                guard object["method"] as? String != nil else {
                    throw ClientError.invalidResponse
                }
                return true
            } catch {
                close(with: error)
                return false
            }
        }

        private func takePending(id: Int) -> CheckedContinuation<String, Error>? {
            let snapshot = withStateLock {
                let continuation = pending.removeValue(forKey: id)
                responseInterceptors.removeValue(forKey: id)
                let timeoutTask = continuation == nil ? nil : timeoutTasks.removeValue(forKey: id)
                return (continuation, timeoutTask)
            }
            snapshot.1?.cancel()
            return snapshot.0
        }

        private func installInterceptingTask(id: Int, task: Task<Void, Never>) {
            let shouldCancelTask = withStateLock {
                guard var response = interceptingResponses[id] else { return true }
                response.task = task
                interceptingResponses[id] = response
                return false
            }
            if shouldCancelTask {
                task.cancel()
            }
        }

        private func takeIntercepting(
            id: Int,
            cancelInterceptorTask: Bool
        ) -> InterceptingResponse? {
            let snapshot = withStateLock {
                let response = interceptingResponses.removeValue(forKey: id)
                let timeoutTask = response == nil ? nil : timeoutTasks.removeValue(forKey: id)
                let interceptorTask = cancelInterceptorTask ? response?.task : nil
                return (response, timeoutTask, interceptorTask)
            }
            snapshot.1?.cancel()
            snapshot.2?.cancel()
            return snapshot.0
        }

        private func takePendingResponse(
            id: Int
        ) -> (
            continuation: CheckedContinuation<String, Error>?,
            interceptor: (@Sendable (String) async throws -> String)?,
            isIntercepting: Bool
        ) {
            let snapshot = withStateLock {
                let continuation = pending.removeValue(forKey: id)
                let interceptor = responseInterceptors.removeValue(forKey: id)
                let isIntercepting = continuation != nil && interceptor != nil && !isClosed
                if isIntercepting, let continuation {
                    interceptingResponses[id] = InterceptingResponse(continuation: continuation)
                }
                let timeoutTask = isIntercepting ? nil : timeoutTasks.removeValue(forKey: id)
                return (continuation, interceptor, isIntercepting, timeoutTask)
            }
            snapshot.3?.cancel()
            return (snapshot.0, snapshot.1, snapshot.2)
        }

        @discardableResult
        private func failPending(id: Int, error: Error) -> Bool {
            guard let continuation = takePending(id: id) else { return false }
            continuation.resume(throwing: error)
            return true
        }

        @discardableResult
        private func completeIntercepting(id: Int, returning rawJSON: String) -> Bool {
            guard let response = takeIntercepting(id: id, cancelInterceptorTask: false) else { return false }
            response.continuation.resume(returning: rawJSON)
            return true
        }

        @discardableResult
        private func failIntercepting(id: Int, error: Error) -> Bool {
            guard let response = takeIntercepting(id: id, cancelInterceptorTask: true) else { return false }
            response.continuation.resume(throwing: error)
            return true
        }

        @discardableResult
        private func failRequest(id: Int, error: Error) -> Bool {
            if failPending(id: id, error: error) {
                return true
            }
            return failIntercepting(id: id, error: error)
        }

        private func close(with error: Error) {
            let snapshot: (
                activeFD: Int32,
                pendingContinuations: [CheckedContinuation<String, Error>],
                interceptingContinuations: [CheckedContinuation<String, Error>],
                tasks: [Task<Void, Never>]
            ) = withStateLock {
                guard !isClosed else { return (-1, [], [], []) }
                isClosed = true
                let activeFD = fd
                fd = -1
                let pendingContinuations = Array(pending.values)
                let intercepting = Array(interceptingResponses.values)
                let interceptorTasks = intercepting.compactMap { response -> Task<Void, Never>? in
                    response.task
                }
                let tasks = Array(timeoutTasks.values) + interceptorTasks
                pending.removeAll()
                timeoutTasks.removeAll()
                responseInterceptors.removeAll()
                interceptingResponses.removeAll()
                let interceptingContinuations = intercepting.map { response -> CheckedContinuation<String, Error> in
                    response.continuation
                }
                return (activeFD, pendingContinuations, interceptingContinuations, tasks)
            }
            if snapshot.activeFD >= 0 {
                Darwin.close(snapshot.activeFD)
            }
            snapshot.tasks.forEach { $0.cancel() }
            for continuation in snapshot.pendingContinuations + snapshot.interceptingContinuations {
                continuation.resume(throwing: error)
            }
        }

        private func withStateLock<T>(_ operation: () throws -> T) rethrows -> T {
            stateLock.lock()
            defer { stateLock.unlock() }
            return try operation()
        }
    }

    /// A Context Builder agent for tests: it records the discovery message, reports the run's MCP
    /// routing as the agent's own connection would, streams `reply`, and finishes.
    private final class ContextBuilderRoutedReplyProvider: HeadlessAgentProvider, @unchecked Sendable {
        private let reply: String
        private let lock = NSLock()
        private var recordedUserMessages: [String] = []
        private var discoveryHook: (@MainActor @Sendable (UUID) async -> Void)?

        init(reply: String) {
            self.reply = reply
        }

        var userMessages: [String] {
            lock.withLock { recordedUserMessages }
        }

        /// Runs for each run after its routing is reported and before the reply streams, while the
        /// run's discovery is in progress and before its final context is committed.
        func setDiscoveryHook(_ hook: (@MainActor @Sendable (UUID) async -> Void)?) {
            lock.withLock { discoveryHook = hook }
        }

        func streamAgentMessage(
            _ message: AgentMessage,
            runID: UUID?
        ) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
            lock.withLock { recordedUserMessages.append(message.userMessage) }
            if let runID {
                await MCPRoutingWaiter.notifyConnectionObserved(runID: runID)
                await MCPRoutingWaiter.notifyRouted(runID: runID)
                if let discoveryHook = lock.withLock({ discoveryHook }) {
                    await discoveryHook(runID)
                }
            }
            let reply = reply
            return AsyncThrowingStream { continuation in
                continuation.yield(AIStreamResult(type: "content", text: reply))
                continuation.finish()
            }
        }

        func dispose() async {}
    }

    private final class ContextBuilderCommitReceipts {
        var values: [MCPServerViewModel.ContextBuilderCommittedTabSnapshot] = []
    }

    @MainActor
    private final class FrozenDiscoveryContexts {
        var values: [MCPServerViewModel.TabContextSnapshot] = []
    }

    @MainActor
    private final class AgentWorktreeBindingStateBox {
        var value: AgentSessionWorktreeBindingState = .unhydrated
    }

    @MainActor
    private final class ReviewRequestReceipts {
        var requests: [AIMessage] = []
        var finalAuthorizationAttempts = 0
    }

    private enum ClientFixtureError: Error {
        case exactAbsoluteCatalogMiss
        case requiredToolsMissing([String])
        case routingServiceUnavailable
    }

#endif
