@testable import RepoPromptApp
@testable import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    @MainActor
    final class WorkspaceDuplicateCleanupTests: XCTestCase {
        private var originalMCPAutoStart = false
        private var originalStoragePath: String?
        private var storageRoot: URL!
        private var agentWorkspaceRoot: URL!
        private var chatWorkspaceRoot: URL!
        private var managers: [WorkspaceManagerViewModel] = []

        override func setUp() async throws {
            try await super.setUp()
            originalMCPAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            originalStoragePath = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("WorkspaceDuplicateCleanupTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            agentWorkspaceRoot = storageRoot.appendingPathComponent("AgentWorkspaces", isDirectory: true)
            chatWorkspaceRoot = storageRoot.appendingPathComponent("ChatWorkspaces", isDirectory: true)
            try FileManager.default.createDirectory(at: agentWorkspaceRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: chatWorkspaceRoot, withIntermediateDirectories: true)
            await AgentSessionDataService.shared.test_setWorkspaceRootOverride(agentWorkspaceRoot)
            await ChatDataService.test_setWorkspaceRootOverride(chatWorkspaceRoot)
            UserDefaults.standard.set(storageRoot.path, forKey: "GlobalCustomStorageURL")
            await WorkspaceManagerViewModel.WorkspaceDiskWriter.shared.removeAllForTesting()
        }

        override func tearDown() async throws {
            managers.forEach { $0.prepareForWindowClose() }
            managers.removeAll()
            await WorkspaceManagerViewModel.WorkspaceDiskWriter.shared.removeAllForTesting()
            await AgentSessionDataService.shared.test_setWorkspaceRootOverride(nil)
            await ChatDataService.test_setWorkspaceRootOverride(nil)
            try? FileManager.default.removeItem(at: storageRoot)
            if let originalStoragePath {
                UserDefaults.standard.set(originalStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
            GlobalSettingsStore.shared.setMCPAutoStart(originalMCPAutoStart, commit: false)
            try await super.tearDown()
        }

        func testProjectionKeepsPendingInactiveSelectionUntilItsOwnDocumentChanges() async throws {
            let inactiveTab = ComposeTabState(
                name: "Inactive",
                selection: StoredSelection(selectedPaths: ["/tmp/old.swift"])
            )
            let activeTab = ComposeTabState(name: "Active")
            let workspace = WorkspaceModel(
                name: "Selection",
                repoPaths: ["/tmp"],
                composeTabs: [activeTab, inactiveTab],
                activeComposeTabID: activeTab.id
            )
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "inactive-selection-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -790)
            let peer = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -791)
            let manager = makeManager(windowID: -790, domainWorkspaceAuthorityClient: client)
            await manager.awaitInitialized()
            let bridge = DomainWorkspacePresentationBridge(workspaceManager: manager, client: client)
            bridge.start()
            defer { bridge.stop() }
            await bridge.awaitInitialProjection()

            let identity = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: inactiveTab.id)
            var updatedTab = try XCTUnwrap(manager.composeTab(for: identity))
            let expectedSelection = StoredSelection(selectedPaths: ["/tmp/new.swift"])
            updatedTab.selection = expectedSelection
            XCTAssertTrue(manager.updateComposeTabStoredOnly(updatedTab, inWorkspaceID: workspace.id))

            let unrelated = WorkspaceModel(name: "Other", repoPaths: ["/tmp/other"])
            let outcome = try await peer.create(unrelated, fileURL: workspaceFileURL(for: unrelated))
            XCTAssertEqual(outcome.disposition, .applied)
            let unrelatedSequence = await runtime.workspaceStore.snapshot().publicationSequence
            let unrelatedProjected = await bridge.waitUntilProjected(through: unrelatedSequence)
            XCTAssertTrue(unrelatedProjected)
            XCTAssertEqual(manager.composeTab(for: identity)?.selection, expectedSelection)

            let current = try XCTUnwrap(manager.workspace(withID: workspace.id))
            let savedURL = try await manager.saveWorkspaceToFileAsync(current)
            let saved = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: savedURL))
            XCTAssertEqual(saved.composeTabs.first { $0.id == inactiveTab.id }?.selection, expectedSelection)

            let remoteSelection = StoredSelection(selectedPaths: ["/tmp/remote.swift"])
            var remote = saved
            let tabIndex = try XCTUnwrap(remote.composeTabs.firstIndex { $0.id == inactiveTab.id })
            remote.composeTabs[tabIndex].selection = remoteSelection
            let baselineSnapshot = await peer.canonicalWorkspaceSnapshot(workspace.id)
            let baseline = try XCTUnwrap(baselineSnapshot)
            let remoteOutcome = try await peer.replaceWorking(
                remote,
                fileURL: savedURL,
                expectedWorkspaceRevision: baseline.revisions.workingRevision
            )
            XCTAssertEqual(remoteOutcome.disposition, .applied)
            let remoteSequence = await runtime.workspaceStore.snapshot().publicationSequence
            let remoteProjected = await bridge.waitUntilProjected(through: remoteSequence)
            XCTAssertTrue(remoteProjected)
            XCTAssertEqual(manager.composeTab(for: identity)?.selection, remoteSelection)
        }

        func testSelfEchoDoesNotAdoptNewerRevisionFromAnotherWindow() async throws {
            let workspace = WorkspaceModel(
                name: "Self echo race",
                repoPaths: ["/tmp/self-echo-race"]
            )
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])

            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "self-echo-race-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -792)
            let peer = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -793)
            let manager = makeManager(windowID: -792, domainWorkspaceAuthorityClient: client)
            await manager.awaitInitialized()
            let bridge = DomainWorkspacePresentationBridge(workspaceManager: manager, client: client)
            bridge.start()
            defer { bridge.stop() }
            await bridge.awaitInitialProjection()

            // Hold window one's own echo until window two has committed, so the echo is handled
            // while the authority already holds a newer document than the echoed revision.
            let baselineSequence = await runtime.workspaceStore.snapshot().publicationSequence
            let echoHeld = WorkspaceDuplicateCleanupSuspensionGate()
            let releaseEcho = WorkspaceDuplicateCleanupSuspensionGate()
            bridge.setEventWillBeginHandlerForTesting { event in
                guard event.workspaceID == workspace.id,
                      event.kind == .workingStateCommitted,
                      event.sequence > baselineSequence
                else { return }
                await echoHeld.open()
                await releaseEcho.wait()
            }
            defer {
                Task { await releaseEcho.open() }
                bridge.setEventWillBeginHandlerForTesting(nil)
            }

            let initialSnapshot = await client.snapshot()
            let initialRow = try XCTUnwrap(initialSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })

            // Step 1: window one commits a prompt edit.
            var windowOneEdit = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: initialRow.document.documentBytes
            )
            windowOneEdit.currentPromptText = "Prompt from window one"
            let windowOneOutcome = try await client.replaceWorking(
                windowOneEdit,
                fileURL: initialRow.document.fileURL,
                expectedWorkspaceRevision: initialRow.revisions.workingRevision
            )
            XCTAssertEqual(windowOneOutcome.disposition, .applied)
            let windowOneRevision = try XCTUnwrap(
                windowOneOutcome.after?.workingRevision
                    ?? windowOneOutcome.workspace?.revisions.workingRevision
            )

            // Step 2: window two commits a pinned tab from window one's revision while window one
            // still holds its own echo.
            await echoHeld.wait()
            var windowTwoEdit = windowOneEdit
            let pinnedTab = ComposeTabState(name: "Pinned by window two", isPinned: true)
            windowTwoEdit.composeTabs.append(pinnedTab)
            let windowTwoOutcome = try await peer.replaceWorking(
                windowTwoEdit,
                fileURL: initialRow.document.fileURL,
                expectedWorkspaceRevision: windowOneRevision
            )
            XCTAssertEqual(windowTwoOutcome.disposition, .applied)

            // Step 3: both windows handle their events.
            let latestSequence = await runtime.workspaceStore.snapshot().publicationSequence
            await releaseEcho.open()
            let projected = await bridge.waitUntilProjected(through: latestSequence)
            XCTAssertTrue(projected)

            let latestSnapshot = await client.canonicalWorkspaceSnapshot(workspace.id)
            let latest = try XCTUnwrap(latestSnapshot)
            let projectedWorkspace = try XCTUnwrap(manager.workspace(withID: workspace.id))
            XCTAssertTrue(
                projectedWorkspace.composeTabs.contains { $0.id == pinnedTab.id },
                "Window one must show the tab window two committed while its own echo was pending."
            )
            XCTAssertEqual(projectedWorkspace.currentPromptText, windowOneEdit.currentPromptText)
            XCTAssertEqual(
                manager.debugDomainAuthorityBaseline(for: workspace.id).revisions,
                latest.revisions
            )

            // Step 4: window one edits the prompt again and saves. The tab must survive.
            var nextEdit = projectedWorkspace
            nextEdit.currentPromptText = "Next edit from window one"
            _ = try await manager.saveWorkspaceToFileAsync(
                nextEdit,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: false
            )
            let authoritative = try await authoritativeWorkspace(workspace.id, in: runtime)
            XCTAssertEqual(authoritative.currentPromptText, nextEdit.currentPromptText)
            XCTAssertTrue(
                authoritative.composeTabs.contains { $0.id == pinnedTab.id },
                "Window one's next save must not remove the tab window two added."
            )
        }

        func testAuthoritativeRetirementSurvivesReloadPreservesSidecarsAndUnhideRestoresDetection() async throws {
            let mergedPromptID = UUID()
            let duplicateTabID = UUID()
            let duplicateAgentSessionID = UUID()
            let duplicateChatSessionID = UUID()
            let canonical = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 200),
                name: "Canonical",
                repoPaths: ["/tmp/shared-workspace-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 100),
                name: "User Hidden Duplicate",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100),
                selectedMetaPromptIDs: [mergedPromptID],
                isHiddenInMenus: true,
                composeTabs: [
                    ComposeTabState(
                        id: duplicateTabID,
                        name: "Recovered history",
                        activeChatSessionID: duplicateChatSessionID,
                        activeAgentSessionID: duplicateAgentSessionID
                    )
                ],
                activeComposeTabID: duplicateTabID
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])

            let chatsDirectory = sidecarWorkspaceDirectory(for: duplicate, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
            let agentSessionsDirectory = sidecarWorkspaceDirectory(for: duplicate, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            let chatSidecarURL = chatsDirectory.appendingPathComponent(
                "ChatSession-\(duplicateChatSessionID.uuidString).json"
            )
            let agentSidecarURL = agentSessionsDirectory.appendingPathComponent(
                "AgentSession-\(duplicateAgentSessionID.uuidString).json"
            )
            try FileManager.default.createDirectory(at: chatsDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: agentSessionsDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(ChatSession(
                id: duplicateChatSessionID,
                workspaceID: duplicate.id,
                composeTabID: duplicateTabID,
                name: "Recovered Oracle history",
                messages: [
                    StoredMessage(
                        isUser: false,
                        rawText: "Recovered transcript content",
                        sequenceIndex: 0
                    )
                ]
            )).write(to: chatSidecarURL, options: .atomic)
            try JSONEncoder().encode(AgentSession(
                id: duplicateAgentSessionID,
                workspaceID: duplicate.id,
                composeTabID: duplicateTabID,
                name: "Recovered Agent history",
                itemCount: 7
            )).write(to: agentSidecarURL, options: .atomic)

            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-duplicate-retirement-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }
            let bootstrappedSnapshot = await runtime.workspaceStore.snapshot()
            let bootstrappedWorkspaceIDs = Set(bootstrappedSnapshot.workspaces.map(\.document.workspaceID))
            XCTAssertEqual(bootstrappedWorkspaceIDs, Set([canonical.id, duplicate.id]))
            let authorityClient = DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore,
                windowID: -781
            )
            let canonicalSnapshot = try XCTUnwrap(bootstrappedSnapshot.workspaces.first {
                $0.document.workspaceID == canonical.id
            })
            let materializeOutcome = try await authorityClient.replaceWorking(
                canonical,
                fileURL: workspaceFileURL(for: canonical),
                expectedWorkspaceRevision: canonicalSnapshot.revisions.workingRevision
            )
            XCTAssertTrue(
                materializeOutcome.disposition == .applied
                    || materializeOutcome.disposition == .unchanged
                    || materializeOutcome.disposition == .deduplicated
            )

            let manager = makeManager(
                windowID: -781,
                domainWorkspaceAuthorityClient: authorityClient
            )
            let backupDirectory = storageRoot.appendingPathComponent("cleanup-backups", isDirectory: true)
            manager.setDuplicateCleanupBackupDirectoryForTesting(backupDirectory)
            await manager.awaitInitialized()
            let presentationBridge = DomainWorkspacePresentationBridge(
                workspaceManager: manager,
                client: authorityClient
            )
            presentationBridge.start()
            defer { presentationBridge.stop() }
            let initialProjectionSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedInitial = await presentationBridge.waitUntilProjected(through: initialProjectionSequence)
            XCTAssertTrue(projectedInitial)

            let canonicalIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == canonical.id })
            let projectedCanonical = manager.workspaces[canonicalIndex]
            var mismatchedCanonical = projectedCanonical
            mismatchedCanonical.currentPromptText = "Uncommitted cleanup attempt"
            manager.workspaces[canonicalIndex] = mismatchedCanonical
            let authoritySnapshot = await authorityClient.snapshot()
            let canonicalBeforeLocalSave = try XCTUnwrap(authoritySnapshot.workspaces.first {
                $0.document.workspaceID == canonical.id
            })
            let suppressedOlderEcho = await presentationBridge.suppressSelfEchoForTesting(DomainWorkspaceEvent(
                runtimeID: runtime.identity.runtimeID,
                sequence: authoritySnapshot.publicationSequence,
                catalogRevision: authoritySnapshot.catalogRevision,
                kind: .workingStateCommitted,
                workspaceID: canonical.id,
                contextID: nil,
                operationID: UUID(),
                origin: .appPresentation(windowID: -781),
                revisions: nil,
                timestamp: Date(),
                diagnostic: nil
            ))
            XCTAssertTrue(suppressedOlderEcho)
            XCTAssertEqual(
                manager.workspace(withID: canonical.id)?.currentPromptText,
                mismatchedCanonical.currentPromptText,
                "An older accepted self-echo must not overwrite a newer local edit."
            )
            let baselineAfterOlderEcho = manager.debugDomainAuthorityBaseline(for: canonical.id)
            XCTAssertEqual(baselineAfterOlderEcho.revisions, canonicalBeforeLocalSave.revisions)
            XCTAssertEqual(baselineAfterOlderEcho.digest, canonicalBeforeLocalSave.document.contentDigest)

            let projectionClient = DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore,
                windowID: -790
            )
            let projectionSnapshot = await projectionClient.snapshot()
            let projectionDuplicate = try XCTUnwrap(projectionSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            var projectionTrigger = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: projectionDuplicate.document.documentBytes,
                fileURL: projectionDuplicate.document.fileURL
            )
            projectionTrigger.currentPromptText = "Unrelated projection trigger"
            let projectionOutcome = try await projectionClient.save(
                projectionTrigger,
                fileURL: projectionDuplicate.document.fileURL,
                expectedWorkspaceRevision: projectionDuplicate.revisions.workingRevision,
                expectedContentDigest: projectionDuplicate.document.contentDigest
            )
            XCTAssertTrue(
                projectionOutcome.disposition == .applied
                    || projectionOutcome.disposition == .unchanged
                    || projectionOutcome.disposition == .deduplicated
            )
            let projectionSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedTrigger = await presentationBridge.waitUntilProjected(through: projectionSequence)
            XCTAssertTrue(projectedTrigger)
            XCTAssertEqual(
                manager.workspace(withID: canonical.id)?.currentPromptText,
                mismatchedCanonical.currentPromptText,
                "An unrelated projection must not reapply an older accepted self-echo."
            )

            _ = try await manager.saveWorkspaceToFileAsync(
                mismatchedCanonical,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: false
            )
            let canonicalAfterLocalSave = try await authoritativeWorkspace(canonical.id, in: runtime)
            XCTAssertEqual(
                canonicalAfterLocalSave.currentPromptText,
                mismatchedCanonical.currentPromptText,
                "The preserved local edit must save from the advanced authority baseline."
            )

            // Runtime and the manager bootstrapped both records; now make the retired legacy index
            // stale. Cleanup must re-plan from DomainRuntime rather than making it authoritative.
            try writeLegacyIndex([canonical])

            XCTAssertEqual(
                manager.duplicateWorkspaceGroups().count,
                1,
                "A user-hidden, unretired workspace must remain detectable as a duplicate."
            )
            if manager.activeWorkspaceID != canonical.id {
                let canonicalSwitch = try await manager.requestWorkspaceSwitch(
                    to: XCTUnwrap(manager.workspace(withID: canonical.id)),
                    saveState: false,
                    reason: "duplicateCleanupTestSetup"
                )
                XCTAssertTrue(canonicalSwitch.didSwitch)
            }
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 1)
            XCTAssertEqual(cleanup.retiredWorkspaceIDs, [duplicate.id])
            XCTAssertTrue(cleanup.skipped.isEmpty, "Unexpected skips: \(cleanup.skipped)")
            XCTAssertEqual(cleanup.backupURL?.deletingLastPathComponent(), backupDirectory)
            XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(cleanup.backupURL).path))

            let locallyRetired = try XCTUnwrap(manager.workspace(withID: duplicate.id))
            XCTAssertTrue(locallyRetired.isHiddenInMenus)
            XCTAssertEqual(locallyRetired.consolidatedIntoWorkspaceID, canonical.id)
            let staleHideResult = try await manager.setWorkspaceHiddenFromSnapshot(
                duplicate,
                hidden: true
            )
            XCTAssertEqual(staleHideResult.consolidatedIntoWorkspaceID, canonical.id)
            var rejectedStaleOrdinaryUnhide = false
            do {
                _ = try await manager.setWorkspaceHiddenFromSnapshot(
                    duplicate,
                    hidden: false
                )
            } catch {
                rejectedStaleOrdinaryUnhide = true
            }
            XCTAssertTrue(rejectedStaleOrdinaryUnhide)
            XCTAssertEqual(
                manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID,
                canonical.id
            )
            let staleManager = makeManager(windowID: -789)
            await staleManager.awaitInitialized()
            let staleSwitch = await staleManager.switchWorkspace(
                to: duplicate,
                saveState: false,
                reason: "staleRetiredRecoveryTest"
            )
            XCTAssertFalse(staleSwitch.didSwitch)
            XCTAssertNotEqual(staleManager.activeWorkspaceID, duplicate.id)
            XCTAssertEqual(
                staleManager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID,
                canonical.id
            )

            let staleIndexEntries = try legacyIndexEntries()
            XCTAssertEqual(staleIndexEntries.map(\.id), [canonical.id])

            let authorityInventory = await manager.loadWorkspaceSnapshotFromDisk()
            let authorityUserInventory = authorityInventory.filter { !$0.isSystemWorkspace }
            XCTAssertEqual(Set(authorityUserInventory.map(\.id)), Set([canonical.id, duplicate.id]))
            let defaultInventory = WindowRoutingService.workspaceInventoryModels(
                authorityInventory,
                authorityIncompleteWorkspaceIDs: manager.pendingConsolidatedRestoreIDs,
                includeHidden: false
            )
            XCTAssertEqual(defaultInventory.filter { !$0.isSystemWorkspace }.map(\.id), [canonical.id])
            let recoveryInventory = WindowRoutingService.workspaceInventoryModels(
                authorityInventory,
                authorityIncompleteWorkspaceIDs: manager.pendingConsolidatedRestoreIDs,
                includeHidden: true
            )
            let inventoryRetired = try XCTUnwrap(recoveryInventory.first { $0.id == duplicate.id })
            XCTAssertTrue(inventoryRetired.isHiddenInMenus)
            XCTAssertEqual(inventoryRetired.consolidatedIntoWorkspaceID, canonical.id)

            let markedSwitch = await manager.requestWorkspaceSwitch(to: inventoryRetired)
            XCTAssertFalse(markedSwitch.didSwitch)

            let authoritativeCanonical = try await authoritativeWorkspace(
                canonical.id,
                in: runtime
            )
            XCTAssertTrue(authoritativeCanonical.selectedMetaPromptIDs.contains(mergedPromptID))
            let mergedTab = try XCTUnwrap(authoritativeCanonical.composeTabs.first {
                $0.id == duplicateTabID
            })
            XCTAssertEqual(mergedTab.activeAgentSessionID, duplicateAgentSessionID)
            XCTAssertEqual(mergedTab.activeChatSessionID, duplicateChatSessionID)

            let canonicalChatSidecarURL = sidecarWorkspaceDirectory(for: canonical, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
                .appendingPathComponent(chatSidecarURL.lastPathComponent)
            let canonicalAgentSidecarURL = sidecarWorkspaceDirectory(for: canonical, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
                .appendingPathComponent(agentSidecarURL.lastPathComponent)
            let migratedChat = try JSONDecoder().decode(
                ChatSession.self,
                from: Data(contentsOf: canonicalChatSidecarURL)
            )
            let migratedAgent = try JSONDecoder().decode(
                AgentSession.self,
                from: Data(contentsOf: canonicalAgentSidecarURL)
            )
            XCTAssertEqual(migratedChat.workspaceID, canonical.id)
            XCTAssertEqual(migratedChat.composeTabID, duplicateTabID)
            XCTAssertEqual(migratedChat.messages.map(\.rawText), ["Recovered transcript content"])
            XCTAssertEqual(migratedAgent.workspaceID, canonical.id)
            XCTAssertEqual(migratedAgent.composeTabID, duplicateTabID)
            XCTAssertEqual(migratedAgent.name, "Recovered Agent history")
            XCTAssertEqual(migratedAgent.effectiveItemCount, 7)

            let authoritativeRetired = try await authoritativeWorkspace(
                duplicate.id,
                in: runtime
            )
            XCTAssertTrue(authoritativeRetired.isHiddenInMenus)
            XCTAssertEqual(authoritativeRetired.consolidatedIntoWorkspaceID, canonical.id)
            XCTAssertTrue(FileManager.default.fileExists(atPath: chatSidecarURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: agentSidecarURL.path))

            let retiredProjectionSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedRetirement = await presentationBridge.waitUntilProjected(through: retiredProjectionSequence)
            XCTAssertTrue(projectedRetirement)
            let unrelated = WorkspaceModel(
                name: "Unrelated projection trigger",
                repoPaths: ["/tmp/unrelated-projection-trigger"]
            )
            let unrelatedOutcome = try await authorityClient.create(
                unrelated,
                fileURL: workspaceFileURL(for: unrelated)
            )
            XCTAssertEqual(unrelatedOutcome.disposition, .applied)
            let unrelatedProjectionSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedUnrelated = await presentationBridge.waitUntilProjected(through: unrelatedProjectionSequence)
            XCTAssertTrue(projectedUnrelated)
            XCTAssertEqual(
                manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID,
                canonical.id,
                "A later projection must not resurrect the bridge's pre-retirement model."
            )

            // Make the reload assertion start false, so the wait proves the authority projection
            // completed instead of passing immediately on the already-projected retirement.
            manager.applyWorkspaceHiddenStateInMemory(
                workspaceID: duplicate.id,
                hidden: false,
                consolidatedIntoWorkspaceID: nil,
                dateModified: Date()
            )
            XCTAssertEqual(
                manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID,
                canonical.id,
                "A stale hidden-state fan-out must not erase a newer retirement marker."
            )
            let retiredIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == duplicate.id })
            manager.workspaces[retiredIndex].consolidatedIntoWorkspaceID = nil
            manager.reloadWorkspacesFromDisk()
            let reloadDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID != canonical.id,
                  ContinuousClock.now < reloadDeadline
            {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID, canonical.id)
            XCTAssertTrue(manager.duplicateWorkspaceGroups().isEmpty)

            let projectedRetired = try XCTUnwrap(manager.workspace(withID: duplicate.id))
            let restoreGate = WorkspaceDuplicateCleanupSuspensionGate()
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, _ in
                guard workspaceID == duplicate.id else { return }
                await restoreGate.wait()
            }
            let restoreTask = Task { @MainActor in
                try await manager.setWorkspaceHiddenFromSnapshot(
                    inventoryRetired,
                    hidden: false
                )
            }
            let pendingDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !manager.pendingConsolidatedRestoreIDs.contains(duplicate.id),
                  ContinuousClock.now < pendingDeadline
            {
                await Task.yield()
            }
            XCTAssertTrue(manager.pendingConsolidatedRestoreIDs.contains(duplicate.id))
            let blockedSwitch = await manager.requestWorkspaceSwitch(to: projectedRetired)
            XCTAssertFalse(blockedSwitch.didSwitch)
            await restoreGate.open()
            let restored = try await restoreTask.value
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            XCTAssertFalse(restored.isHiddenInMenus)
            XCTAssertNil(restored.consolidatedIntoWorkspaceID)
            XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(duplicate.id))
            var rejectedStaleRetiredHide = false
            do {
                _ = try await manager.setWorkspaceHiddenFromSnapshot(
                    inventoryRetired,
                    hidden: true
                )
            } catch {
                rejectedStaleRetiredHide = true
            }
            XCTAssertTrue(rejectedStaleRetiredHide)
            XCTAssertNil(manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID)

            let authoritativeRestored = try await authoritativeWorkspace(
                duplicate.id,
                in: runtime
            )
            XCTAssertFalse(authoritativeRestored.isHiddenInMenus)
            XCTAssertNil(authoritativeRestored.consolidatedIntoWorkspaceID)
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: chatSidecarURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: agentSidecarURL.path))

            // The restore made it visible. That is saved, so it isn't a change that wins over another window's.
            var hiddenElsewhere = authoritativeRestored
            hiddenElsewhere.isHiddenInMenus = true
            let restoredSnapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(duplicate.id)
            let hideOutcome = try await DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -799).save(
                hiddenElsewhere,
                fileURL: workspaceFileURL(for: duplicate),
                expectedWorkspaceRevision: XCTUnwrap(restoredSnapshot).revisions.workingRevision,
                expectedContentDigest: nil
            )
            XCTAssertEqual(hideOutcome.disposition, .applied)
            let hiddenSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedHide = await presentationBridge.waitUntilProjected(through: hiddenSequence)
            XCTAssertTrue(projectedHide)
            XCTAssertEqual(manager.workspace(withID: duplicate.id)?.isHiddenInMenus, true)
        }

        func testConcurrentAuthorityUpdateWinsInsteadOfBeingOverwrittenByCleanup() async throws {
            let mergedPromptID = UUID()
            let canonical = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 200),
                name: "Canonical",
                repoPaths: ["/tmp/concurrent-cleanup-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 100),
                name: "Duplicate",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100),
                selectedMetaPromptIDs: [mergedPromptID],
                composeTabs: [ComposeTabState(name: "Only in the duplicate", promptText: "duplicate")]
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])

            let configuration = DomainRuntimeConfiguration(
                mode: .app,
                profileIdentifier: "workspace-duplicate-concurrent-save-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            )
            let runtime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            let competingRuntime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            try await runtime.start()
            try await competingRuntime.start()
            defer {
                Task {
                    _ = await runtime.shutdown()
                    _ = await competingRuntime.shutdown()
                }
            }

            let managerClient = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -782)
            let externalClient = DomainWorkspaceAuthorityClient(store: competingRuntime.workspaceStore, windowID: -783)
            let manager = makeManager(windowID: -782, domainWorkspaceAuthorityClient: managerClient)
            manager.setDuplicateCleanupBackupDirectoryForTesting(
                storageRoot.appendingPathComponent("cleanup-backups", isDirectory: true)
            )
            await manager.awaitInitialized()
            let presentationBridge = DomainWorkspacePresentationBridge(
                workspaceManager: manager,
                client: managerClient
            )
            presentationBridge.start()
            defer {
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                presentationBridge.stop()
            }
            let initialSnapshot = await runtime.workspaceStore.snapshot()
            let projectedInitial = await presentationBridge.waitUntilProjected(
                through: initialSnapshot.publicationSequence
            )
            XCTAssertTrue(projectedInitial)

            let externalPrompt = "Concurrent authority winner"
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, remainingRetryCount in
                guard workspaceID == canonical.id, remainingRetryCount == 1 else { return }
                do {
                    let before = await externalClient.snapshot()
                    let authoritative = try XCTUnwrap(before.workspaces.first {
                        $0.document.workspaceID == canonical.id
                    })
                    var externalWinner = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                        documentBytes: authoritative.document.documentBytes,
                        fileURL: authoritative.document.fileURL
                    )
                    externalWinner.currentPromptText = externalPrompt
                    externalWinner.dateModified = Date(timeIntervalSince1970: 300)
                    let outcome = try await externalClient.save(
                        externalWinner,
                        fileURL: authoritative.document.fileURL,
                        expectedWorkspaceRevision: authoritative.revisions.workingRevision,
                        expectedContentDigest: authoritative.document.contentDigest
                    )
                    XCTAssertTrue(
                        outcome.disposition == .applied
                            || outcome.disposition == .unchanged
                            || outcome.disposition == .deduplicated
                    )
                } catch {
                    XCTFail("Failed to install concurrent authority winner: \(error)")
                }
            }

            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 0)
            XCTAssertTrue(cleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(cleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("persist_failed:")
            }, "Unexpected skips: \(cleanup.skipped)")

            let authoritativeCanonical = try await authoritativeWorkspace(canonical.id, in: runtime)
            XCTAssertEqual(authoritativeCanonical.currentPromptText, externalPrompt)
            XCTAssertFalse(authoritativeCanonical.selectedMetaPromptIDs.contains(mergedPromptID))
            // The window had put the merged workspace into its list before the save failed.
            XCTAssertEqual(manager.workspace(withID: canonical.id), authoritativeCanonical, "the window's copy")

            let finalSnapshot = await runtime.workspaceStore.snapshot()
            let finalCanonical = try XCTUnwrap(finalSnapshot.workspaces.first {
                $0.document.workspaceID == canonical.id
            })
            let managerBaseline = manager.debugDomainAuthorityBaseline(for: canonical.id)
            XCTAssertEqual(managerBaseline.revisions, finalCanonical.revisions)
            XCTAssertEqual(managerBaseline.digest, finalCanonical.document.contentDigest)
            XCTAssertEqual(managerBaseline.health, finalCanonical.health)

            let authoritativeDuplicate = try await authoritativeWorkspace(duplicate.id, in: runtime)
            XCTAssertNil(authoritativeDuplicate.consolidatedIntoWorkspaceID)
            XCTAssertFalse(authoritativeDuplicate.isHiddenInMenus)
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)

            let competingSnapshot = await externalClient.snapshot()
            let competingDuplicate = try XCTUnwrap(competingSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            var externallyRetired = duplicate
            externallyRetired.isHiddenInMenus = true
            externallyRetired.consolidatedIntoWorkspaceID = canonical.id
            externallyRetired.dateModified = Date(timeIntervalSince1970: 400)
            let retirementOutcome = try await externalClient.save(
                externallyRetired,
                fileURL: competingDuplicate.document.fileURL,
                expectedWorkspaceRevision: competingDuplicate.revisions.workingRevision,
                expectedContentDigest: competingDuplicate.document.contentDigest
            )
            XCTAssertTrue(
                retirementOutcome.disposition == .applied
                    || retirementOutcome.disposition == .unchanged
                    || retirementOutcome.disposition == .deduplicated
            )

            let retiredSnapshot = await externalClient.snapshot()
            let retiredDuplicate = try XCTUnwrap(retiredSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            let reservedSavedOperationID = UUID()
            _ = try await externalClient.replaceWorking(
                externallyRetired,
                fileURL: retiredDuplicate.document.fileURL,
                expectedWorkspaceRevision: retiredDuplicate.revisions.workingRevision,
                operationID: reservedSavedOperationID
            )
            let restoreSnapshot = await externalClient.snapshot()
            let restoreBaseline = try XCTUnwrap(restoreSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            var incompleteWorkingRestore = duplicate
            incompleteWorkingRestore.currentPromptText = "Exact incomplete restore"
            let incompleteRestore = try await externalClient.saveFailClosed(
                incompleteWorkingRestore,
                fileURL: restoreBaseline.document.fileURL,
                expectedWorkspaceRevision: restoreBaseline.revisions.workingRevision,
                expectedContentDigest: restoreBaseline.document.contentDigest,
                operationIDs: DomainWorkspaceSaveOperationIDs(
                    working: UUID(),
                    saved: reservedSavedOperationID
                )
            )
            XCTAssertTrue(incompleteRestore.workingCommitted)
            XCTAssertEqual(incompleteRestore.saved?.errorCode, .operationIDCollision)

            let staleRuntimeSnapshot = await managerClient.snapshot()
            let staleRuntimeDuplicate = try XCTUnwrap(staleRuntimeSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            XCTAssertNil(staleRuntimeDuplicate.document.metadata.consolidatedIntoWorkspaceID)
            var staleRename = duplicate
            staleRename.name = "Stale rename"
            let staleRenameOutcome = try await managerClient.save(
                staleRename,
                fileURL: staleRuntimeDuplicate.document.fileURL,
                expectedWorkspaceRevision: staleRuntimeDuplicate.revisions.workingRevision,
                expectedContentDigest: staleRuntimeDuplicate.document.contentDigest
            )
            XCTAssertEqual(staleRenameOutcome.disposition, .conflict)
            XCTAssertEqual(staleRenameOutcome.errorCode, .stateConflict)
            let preservedSnapshot = await managerClient.snapshot()
            let preservedIncomplete = try XCTUnwrap(preservedSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })

            let refreshedStaleRenameOutcome = try await managerClient.save(
                staleRename,
                fileURL: preservedIncomplete.document.fileURL,
                expectedWorkspaceRevision: preservedIncomplete.revisions.workingRevision,
                expectedContentDigest: preservedIncomplete.document.contentDigest
            )
            XCTAssertEqual(refreshedStaleRenameOutcome.disposition, .conflict)
            XCTAssertEqual(refreshedStaleRenameOutcome.errorCode, .stateConflict)

            let finalPreservedSnapshot = await managerClient.snapshot()
            let finalPreservedIncomplete = try XCTUnwrap(finalPreservedSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            XCTAssertNotNil(finalPreservedIncomplete.revisions.dirtyRevision)
            let preservedWorking = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: finalPreservedIncomplete.document.documentBytes
            )
            XCTAssertEqual(preservedWorking.currentPromptText, incompleteWorkingRestore.currentPromptText)
            let stillRetiredOnDisk = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: Data(contentsOf: finalPreservedIncomplete.document.fileURL)
            )
            XCTAssertEqual(stillRetiredOnDisk.consolidatedIntoWorkspaceID, canonical.id)
        }

        func testWorkspaceRetirementMarkerRoundTripsAndDefaultsToNil() throws {
            let canonicalID = UUID()
            let retired = WorkspaceModel(
                name: "Retired",
                repoPaths: ["/tmp/retired"],
                isHiddenInMenus: true,
                consolidatedIntoWorkspaceID: canonicalID
            )
            let roundTripped = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: JSONEncoder().encode(retired)
            )
            XCTAssertEqual(roundTripped.consolidatedIntoWorkspaceID, canonicalID)
            XCTAssertEqual(roundTripped, retired)

            let ordinary = WorkspaceModel(name: "Ordinary", repoPaths: ["/tmp/ordinary"])
            let legacyCompatible = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: JSONEncoder().encode(ordinary)
            )
            XCTAssertNil(legacyCompatible.consolidatedIntoWorkspaceID)
        }

        func testAuthorityRenameKeepsAgentHistoryBesideTheDocumentAfterSwitching() async throws {
            let first = WorkspaceModel(name: "First", repoPaths: [])
            let second = WorkspaceModel(name: "Second", repoPaths: [])
            try writeWorkspace(first)
            try writeWorkspace(second)
            try writeLegacyIndex([first, second])
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-rename-\(UUID())",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state"),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events"),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp"),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -791)
            let manager = makeManager(windowID: -791, domainWorkspaceAuthorityClient: client)
            await manager.awaitInitialized()
            let bridge = DomainWorkspacePresentationBridge(workspaceManager: manager, client: client)
            bridge.start()
            let sequence = await runtime.workspaceStore.snapshot().publicationSequence
            _ = await bridge.waitUntilProjected(through: sequence)
            await AgentSessionDataService.shared.test_setWorkspaceRootOverride(storageRoot)
            await ChatDataService.test_setWorkspaceRootOverride(storageRoot)
            do {
                await manager.switchWorkspace(to: first, saveState: false, reason: "rename test")
                let chat = AgentSession(workspaceID: first.id, name: "Before")
                let store = AgentSessionDataService.shared
                let file = try await store.saveAgentSession(chat, for: first)
                let oracle = try await ChatDataService().saveChatSession(ChatSession(workspaceID: first.id, name: "Oracle"), for: first)
                let before = try [file, oracle].map { try Data(contentsOf: $0) }
                let saved = expectation(forNotification: .workspaceListDidChange, object: nil)
                manager.renameWorkspace(first, newName: "Renamed")
                await fulfillment(of: [saved], timeout: 10)
                let result = await manager.switchWorkspace(to: second, saveState: false, reason: "rename test")
                XCTAssertTrue(result.didSwitch)
                let inventory = await manager.loadWorkspaceSnapshotFromDisk()
                let renamed = try XCTUnwrap(inventory.first { $0.id == first.id })
                XCTAssertEqual(renamed.name, "Renamed")
                let loaded = try await store.loadAgentSession(id: chat.id, for: renamed)
                XCTAssertEqual(loaded?.name, "Before")
                let fresh = try await store.saveAgentSession(AgentSession(name: "After"), for: renamed)
                XCTAssertEqual(fresh.deletingLastPathComponent(), file.deletingLastPathComponent())
                XCTAssertEqual(try [file, oracle].map { try Data(contentsOf: $0) }, before)
                let current = sidecarWorkspaceDirectory(for: renamed, root: storageRoot)
                for family in ["AgentSessions", "Chats"] {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: current.appendingPathComponent(family).path))
                }
            } catch {
                XCTFail("Authority rename failed: \(error)")
            }
            bridge.stop()
            _ = await runtime.shutdown()
        }

        func testCleanupPreservesBothWorkspacesWhenEitherHasSiblingHistory() async throws {
            let canonical = WorkspaceModel(dateModified: Date(timeIntervalSince1970: 200), name: "Keep", repoPaths: ["/tmp/split"], lastUsed: Date(timeIntervalSince1970: 200))
            let duplicate = WorkspaceModel(dateModified: Date(timeIntervalSince1970: 100), name: "Retire", repoPaths: canonical.repoPaths, lastUsed: Date(timeIntervalSince1970: 100))
            for workspace in [canonical, duplicate] {
                try writeWorkspace(workspace)
            }
            try writeLegacyIndex([canonical, duplicate])
            await AgentSessionDataService.shared.test_setWorkspaceRootOverride(storageRoot)
            await ChatDataService.test_setWorkspaceRootOverride(storageRoot)
            let manager = makeManager(windowID: -789)
            manager.setDuplicateCleanupBackupDirectoryForTesting(storageRoot.appendingPathComponent("backups"))
            await manager.awaitInitialized()
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let documents = [canonical, duplicate].map { workspaceFileURL(for: $0) }
            let originals = try documents.map { try Data(contentsOf: $0) }
            for owner in [duplicate, canonical] {
                for (family, prefix) in [("AgentSessions", "AgentSession"), ("Chats", "ChatSession")] {
                    var old = owner
                    old.name = "Earlier"
                    let folder = sidecarWorkspaceDirectory(for: old, root: storageRoot).appendingPathComponent(family)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let id = UUID()
                    let file = folder.appendingPathComponent("\(prefix)-\(id).json")
                    let bytes = try sidecarData(sessionID: id, workspaceID: owner.id, name: "Keep me")
                    try bytes.write(to: file)
                    let result = await manager.consolidateDuplicateWorkspaces()
                    XCTAssertTrue(result.retiredWorkspaceIDs.isEmpty)
                    XCTAssertTrue(result.skipped.contains { $0.workspaceID == duplicate.id && $0.reason == "sibling_chat_history" })
                    XCTAssertEqual(try Data(contentsOf: file), bytes)
                    XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)
                    XCTAssertEqual(try documents.map { try Data(contentsOf: $0) }, originals)
                    try FileManager.default.removeItem(at: file)
                }
            }

            var old = duplicate
            old.name = "Earlier"
            let directory = sidecarWorkspaceDirectory(for: old, root: storageRoot)
            let document = directory.appendingPathComponent("workspace.json")
            try JSONEncoder().encode(canonical).write(to: document)
            let incomplete = await manager.consolidateDuplicateWorkspaces()
            XCTAssertTrue(incomplete.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(incomplete.skipped.contains { $0.reason.hasPrefix("sidecar_preflight_failed") })
            try FileManager.default.removeItem(at: document)
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("_git_data"), withIntermediateDirectories: true)
            let empty = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(Set(empty.retiredWorkspaceIDs), [duplicate.id])
        }

        func testBothSidecarFamiliesPreflightBeforeEitherWrites() async throws {
            let canonical = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 200),
                name: "Canonical preflight target",
                repoPaths: ["/tmp/sidecar-preflight-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 100),
                name: "Duplicate preflight source",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100)
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])

            let sourceAgentDirectory = sidecarWorkspaceDirectory(for: duplicate, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            let sourceChatDirectory = sidecarWorkspaceDirectory(for: duplicate, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceAgentDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sourceChatDirectory, withIntermediateDirectories: true)

            let sessionID = UUID()
            let agentFilename = "AgentSession-\(sessionID.uuidString).json"
            let sourceAgentURL = sourceAgentDirectory.appendingPathComponent(agentFilename)
            try JSONEncoder().encode(AgentSession(
                id: sessionID,
                workspaceID: duplicate.id,
                name: "Prepared only"
            )).write(to: sourceAgentURL, options: .atomic)
            let invalidChatURL = sourceChatDirectory
                .appendingPathComponent("ChatSession-\(UUID().uuidString).json")
            try Data("not-json".utf8).write(to: invalidChatURL, options: .atomic)

            let manager = makeManager(windowID: -786)
            manager.setDuplicateCleanupBackupDirectoryForTesting(
                storageRoot.appendingPathComponent("preflight-backups", isDirectory: true)
            )
            await manager.awaitInitialized()

            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 0)
            XCTAssertTrue(cleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(cleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("sidecar_preflight_failed:")
            })

            let destinationAgentURL = sidecarWorkspaceDirectory(for: canonical, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
                .appendingPathComponent(agentFilename)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destinationAgentURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceAgentURL.path))
            XCTAssertNotNil(manager.workspace(withID: duplicate.id))
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)

            try FileManager.default.removeItem(at: invalidChatURL)
            try FileManager.default.removeItem(at: sourceAgentURL)
            let pendingSessionID = UUID()
            let pendingWriteEntered = WorkspaceDuplicateCleanupSuspensionGate()
            let releasePendingWrite = WorkspaceDuplicateCleanupSuspensionGate()
            await AgentSessionDataService.shared.test_setBeforeSessionWriteHook { url in
                guard url.lastPathComponent == "AgentSession-\(pendingSessionID.uuidString).json" else { return }
                await pendingWriteEntered.open()
                await releasePendingWrite.wait()
            }
            let pendingSave = Task {
                try await AgentSessionDataService.shared.saveAgentSession(
                    AgentSession(
                        id: pendingSessionID,
                        workspaceID: duplicate.id,
                        name: "Pending new source"
                    ),
                    for: duplicate
                )
            }
            await pendingWriteEntered.wait()

            let pendingCleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(pendingCleanup.groupsDetected, 1)
            XCTAssertEqual(pendingCleanup.groupsConsolidated, 0)
            XCTAssertTrue(pendingCleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(pendingCleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("sidecar_migration_failed:")
            })
            XCTAssertNotNil(manager.workspace(withID: duplicate.id))

            await releasePendingWrite.open()
            _ = try await pendingSave.value
            await AgentSessionDataService.shared.test_setBeforeSessionWriteHook(nil)
        }

        func testChatCommitFailureWithdrawsTheAlreadyCommittedAgentBatch() async throws {
            let canonical = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 200),
                name: "Canonical rollback target",
                repoPaths: ["/tmp/sidecar-rollback-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 100),
                name: "Duplicate rollback source",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100)
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])

            let sourceAgentDirectory = sidecarWorkspaceDirectory(for: duplicate, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            let sourceChatDirectory = sidecarWorkspaceDirectory(for: duplicate, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceAgentDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sourceChatDirectory, withIntermediateDirectories: true)

            let agentSessionID = UUID()
            let agentFilename = "AgentSession-\(agentSessionID.uuidString).json"
            let sourceAgentURL = sourceAgentDirectory.appendingPathComponent(agentFilename)
            try JSONEncoder().encode(AgentSession(
                id: agentSessionID,
                workspaceID: duplicate.id,
                name: "Withdrawn on chat failure"
            )).write(to: sourceAgentURL, options: .atomic)

            let chatSessionID = UUID()
            try sidecarData(
                sessionID: chatSessionID,
                workspaceID: duplicate.id,
                name: "Blocked chat"
            ).write(
                to: sourceChatDirectory
                    .appendingPathComponent("ChatSession-\(chatSessionID.uuidString).json"),
                options: .atomic
            )

            // Preflight can read this folder. The Chat commit fails after the Agent copy is published.
            let canonicalChatDirectory = sidecarWorkspaceDirectory(for: canonical, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
            try FileManager.default.createDirectory(at: canonicalChatDirectory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: canonicalChatDirectory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canonicalChatDirectory.path) }

            let manager = makeManager(windowID: -787)
            manager.setDuplicateCleanupBackupDirectoryForTesting(
                storageRoot.appendingPathComponent("rollback-backups", isDirectory: true)
            )
            await manager.awaitInitialized()

            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 0)
            XCTAssertTrue(cleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(cleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("sidecar_migration_failed:")
            })

            let destinationAgentDirectory = sidecarWorkspaceDirectory(for: canonical, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: destinationAgentDirectory.appendingPathComponent(agentFilename).path
            ))
            if let indexData = try? Data(
                contentsOf: destinationAgentDirectory.appendingPathComponent("AgentSessionIndex.json")
            ) {
                XCTAssertFalse(
                    String(decoding: indexData, as: UTF8.self).contains(agentSessionID.uuidString)
                )
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceAgentURL.path))
            XCTAssertNotNil(manager.workspace(withID: duplicate.id))
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)
        }

        func testFailClosedSaveReportsAWorkingOnlyCommit() async throws {
            let canonicalID = UUID()
            let canonical = WorkspaceModel(
                id: canonicalID,
                name: "Phase-aware canonical",
                repoPaths: ["/tmp/phase-aware-save"]
            )
            let workspace = WorkspaceModel(
                id: UUID(),
                name: "Phase-aware save",
                repoPaths: ["/tmp/phase-aware-save"],
                isHiddenInMenus: true,
                consolidatedIntoWorkspaceID: canonicalID
            )
            try writeWorkspace(canonical)
            try writeWorkspace(workspace)
            try writeLegacyIndex([canonical, workspace])

            let configuration = DomainRuntimeConfiguration(
                mode: .app,
                profileIdentifier: "workspace-phase-aware-save-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("phase-runtime", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("phase-events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("phase-tmp", isDirectory: true),
                externalReloadInterval: nil
            )
            let runtime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -784)
            let initialSnapshot = await client.snapshot()
            let initial = try XCTUnwrap(initialSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            let reservedSavedOperationID = UUID()
            let reservation = try await client.replaceWorking(
                workspace,
                fileURL: initial.document.fileURL,
                expectedWorkspaceRevision: initial.revisions.workingRevision,
                operationID: reservedSavedOperationID
            )
            XCTAssertTrue(
                reservation.disposition == .applied
                    || reservation.disposition == .unchanged
                    || reservation.disposition == .deduplicated
            )

            var updated = workspace
            updated.currentPromptText = "Durable working update"
            updated.isHiddenInMenus = false
            updated.consolidatedIntoWorkspaceID = nil
            let outcome = try await client.saveFailClosed(
                updated,
                fileURL: initial.document.fileURL,
                expectedWorkspaceRevision: reservation.after?.workingRevision
                    ?? reservation.workspace?.revisions.workingRevision
                    ?? initial.revisions.workingRevision,
                expectedContentDigest: reservation.resultingDigest
                    ?? reservation.workspace?.document.contentDigest
                    ?? initial.document.contentDigest,
                operationIDs: DomainWorkspaceSaveOperationIDs(
                    working: UUID(),
                    saved: reservedSavedOperationID
                )
            )

            XCTAssertTrue(outcome.workingCommitted)
            XCTAssertEqual(outcome.saved?.errorCode, .operationIDCollision)
            let afterSnapshot = await client.snapshot()
            let after = try XCTUnwrap(afterSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            XCTAssertNotNil(after.revisions.dirtyRevision)
            let authoritative = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: after.document.documentBytes
            )
            XCTAssertEqual(authoritative.currentPromptText, updated.currentPromptText)
            XCTAssertFalse(authoritative.isHiddenInMenus)
            XCTAssertNil(authoritative.consolidatedIntoWorkspaceID)

            let savedRetiredBytes = try Data(contentsOf: after.document.fileURL)
            let stillRetiredOnDisk = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: savedRetiredBytes
            )
            XCTAssertTrue(stillRetiredOnDisk.isHiddenInMenus)
            XCTAssertEqual(stillRetiredOnDisk.consolidatedIntoWorkspaceID, canonicalID)
            try Data("unreadable".utf8).write(to: after.document.fileURL, options: .atomic)

            let secondClient = DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore,
                windowID: -787
            )
            let secondManager = makeManager(
                windowID: -787,
                domainWorkspaceAuthorityClient: secondClient
            )
            await secondManager.awaitInitialized()
            let secondBridge = DomainWorkspacePresentationBridge(
                workspaceManager: secondManager,
                client: secondClient
            )
            secondBridge.start()
            defer { secondBridge.stop() }
            let secondSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let secondProjected = await secondBridge.waitUntilProjected(through: secondSequence)
            XCTAssertTrue(secondProjected)

            let secondInventory = await secondManager.loadWorkspaceSnapshotFromDisk()
            let secondTarget = try XCTUnwrap(secondInventory.first { $0.id == workspace.id })
            XCTAssertNil(secondTarget.consolidatedIntoWorkspaceID)
            XCTAssertTrue(secondManager.pendingConsolidatedRestoreIDs.contains(workspace.id))
            XCTAssertNil(secondManager.workspace(withID: workspace.id)?.consolidatedIntoWorkspaceID)
            XCTAssertTrue(secondManager.duplicateWorkspaceGroups().isEmpty)
            let secondSwitch = await secondManager.requestWorkspaceSwitch(to: secondTarget)
            XCTAssertFalse(secondSwitch.didSwitch)
            secondBridge.stop()

            try savedRetiredBytes.write(to: after.document.fileURL, options: .atomic)

            _ = await runtime.shutdown()

            let restartedRuntime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            try await restartedRuntime.start()
            defer { Task { _ = await restartedRuntime.shutdown() } }

            let restartedSnapshot = await restartedRuntime.workspaceStore.snapshot()
            let restartedRow = try XCTUnwrap(restartedSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            XCTAssertNotNil(restartedRow.revisions.dirtyRevision)
            let restartedWorking = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: restartedRow.document.documentBytes
            )
            XCTAssertNil(restartedWorking.consolidatedIntoWorkspaceID)

            let restartedClient = DomainWorkspaceAuthorityClient(
                store: restartedRuntime.workspaceStore,
                windowID: -788
            )
            let restartedManager = makeManager(
                windowID: -788,
                domainWorkspaceAuthorityClient: restartedClient
            )
            await restartedManager.awaitInitialized()
            let restartedBridge = DomainWorkspacePresentationBridge(
                workspaceManager: restartedManager,
                client: restartedClient
            )
            restartedBridge.start()
            defer { restartedBridge.stop() }
            let restartedSequence = await (restartedRuntime.workspaceStore.snapshot()).publicationSequence
            let restartedProjected = await restartedBridge.waitUntilProjected(through: restartedSequence)
            XCTAssertTrue(restartedProjected)

            let restartedInventory = await restartedManager.loadWorkspaceSnapshotFromDisk()
            let restartedTarget = try XCTUnwrap(restartedInventory.first { $0.id == workspace.id })
            XCTAssertNil(restartedTarget.consolidatedIntoWorkspaceID)
            XCTAssertTrue(restartedManager.pendingConsolidatedRestoreIDs.contains(workspace.id))
            XCTAssertNil(restartedManager.workspace(withID: workspace.id)?.consolidatedIntoWorkspaceID)
            XCTAssertTrue(restartedManager.duplicateWorkspaceGroups().isEmpty)
            let restartedSwitch = await restartedManager.requestWorkspaceSwitch(to: restartedTarget)
            XCTAssertFalse(restartedSwitch.didSwitch)

            let restoreCompletionSnapshot = await restartedClient.snapshot()
            let restoreCompletionBaseline = try XCTUnwrap(restoreCompletionSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            let restoreCompletion = try await restartedClient.saveFailClosed(
                restartedWorking,
                fileURL: restoreCompletionBaseline.document.fileURL,
                expectedWorkspaceRevision: restoreCompletionBaseline.revisions.workingRevision,
                expectedContentDigest: restoreCompletionBaseline.document.contentDigest
            )
            XCTAssertTrue(
                restoreCompletion.finalOutcome?.disposition == .applied
                    || restoreCompletion.finalOutcome?.disposition == .unchanged
                    || restoreCompletion.finalOutcome?.disposition == .deduplicated
            )

            let staleActivationClient = DomainWorkspaceAuthorityClient(
                store: restartedRuntime.workspaceStore,
                windowID: -791
            )
            let staleActivationManager = makeManager(
                windowID: -791,
                domainWorkspaceAuthorityClient: staleActivationClient
            )
            await staleActivationManager.awaitInitialized()
            let staleActivationTarget = try XCTUnwrap(
                staleActivationManager.workspace(withID: workspace.id)
            )
            XCTAssertNil(staleActivationTarget.consolidatedIntoWorkspaceID)

            let reservedRetirementSaveID = UUID()
            let retirementReservation = try await restartedClient.replaceWorking(
                restartedWorking,
                fileURL: restoreCompletionBaseline.document.fileURL,
                expectedWorkspaceRevision: restoreCompletion.finalOutcome?.after?.workingRevision
                    ?? restoreCompletionBaseline.revisions.workingRevision,
                operationID: reservedRetirementSaveID
            )
            let retirementBaselineSnapshot = await restartedClient.snapshot()
            let retirementBaseline = try XCTUnwrap(retirementBaselineSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            var incompleteRetirement = restartedWorking
            incompleteRetirement.isHiddenInMenus = true
            incompleteRetirement.consolidatedIntoWorkspaceID = canonicalID
            let retirement = try await restartedClient.saveFailClosed(
                incompleteRetirement,
                fileURL: retirementBaseline.document.fileURL,
                expectedWorkspaceRevision: retirementReservation.after?.workingRevision
                    ?? retirementBaseline.revisions.workingRevision,
                expectedContentDigest: retirementReservation.resultingDigest
                    ?? retirementBaseline.document.contentDigest,
                operationIDs: DomainWorkspaceSaveOperationIDs(
                    working: UUID(),
                    saved: reservedRetirementSaveID
                )
            )
            XCTAssertTrue(retirement.workingCommitted)
            XCTAssertEqual(retirement.saved?.errorCode, .operationIDCollision)

            let staleActivation = await staleActivationManager.switchWorkspace(
                to: staleActivationTarget,
                saveState: false,
                reason: "workingOnlyRetirementActivationTest"
            )
            XCTAssertFalse(staleActivation.didSwitch)
            XCTAssertNotEqual(staleActivationManager.activeWorkspaceID, workspace.id)
        }

        func testSidecarMigrationRejectsAliasingAndStaleDestinations() throws {
            let fileManager = FileManager.default
            let aliasRoot = storageRoot.appendingPathComponent("sidecar-alias", isDirectory: true)
            let physicalRoot = storageRoot.appendingPathComponent("sidecar-physical", isDirectory: true)
            let physicalFolder = physicalRoot.appendingPathComponent("AgentSessions", isDirectory: true)
            try fileManager.createDirectory(at: physicalFolder, withIntermediateDirectories: true)
            try fileManager.createSymbolicLink(at: aliasRoot, withDestinationURL: physicalRoot)

            XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
                source: physicalFolder,
                destination: aliasRoot.appendingPathComponent("AgentSessions", isDirectory: true)
            )) { error in
                guard case WorkspaceSessionSidecarMigrationError.aliasedSessionFolders = error else {
                    return XCTFail("Expected aliased session folders, got \(error)")
                }
            }

            let absentSessionID = UUID()
            let absentCanonicalID = UUID()
            let absentSource = storageRoot.appendingPathComponent("absent-source", isDirectory: true)
            let absentDestination = storageRoot.appendingPathComponent("absent-destination", isDirectory: true)
            try fileManager.createDirectory(at: absentSource, withIntermediateDirectories: true)
            let absentFilename = "AgentSession-\(absentSessionID.uuidString).json"
            let absentSourceURL = absentSource.appendingPathComponent(absentFilename)
            let absentSourceData = try sidecarData(
                sessionID: absentSessionID,
                workspaceID: UUID(),
                name: "Prepared absent"
            )
            try absentSourceData.write(to: absentSourceURL, options: .atomic)
            let absentCopies = try WorkspaceSessionSidecarMigration.prepareCopies(
                from: absentSource,
                to: absentDestination,
                filenamePrefix: "AgentSession-",
                canonicalWorkspaceID: absentCanonicalID
            )
            let absentBatch = WorkspaceSessionSidecarPreparedBatch(
                sourceFolder: absentSource,
                destinationFolder: absentDestination,
                filenamePrefix: "AgentSession-",
                copies: absentCopies
            )
            try Data("source changed after prepare".utf8).write(to: absentSourceURL, options: .atomic)
            XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.commitPreparedBatch(absentBatch)) { error in
                guard case WorkspaceSessionSidecarMigrationError.sourceChanged = error else {
                    return XCTFail("Expected changed source, got \(error)")
                }
            }
            try absentSourceData.write(to: absentSourceURL, options: .atomic)
            try fileManager.createDirectory(at: absentDestination, withIntermediateDirectories: true)
            let appearedURL = absentDestination.appendingPathComponent(absentFilename)
            let appearedData = Data("appeared after prepare".utf8)
            try appearedData.write(to: appearedURL, options: .atomic)
            XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.commitPreparedBatch(absentBatch)) { error in
                guard case WorkspaceSessionSidecarMigrationError.destinationChanged = error else {
                    return XCTFail("Expected changed absent destination, got \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: appearedURL), appearedData)

            let changedSessionID = UUID()
            let changedSource = storageRoot.appendingPathComponent("changed-source", isDirectory: true)
            let changedDestination = storageRoot.appendingPathComponent("changed-destination", isDirectory: true)
            try fileManager.createDirectory(at: changedSource, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: changedDestination, withIntermediateDirectories: true)
            let changedFilename = "AgentSession-\(changedSessionID.uuidString).json"
            let preparedExistingData = try sidecarData(
                sessionID: changedSessionID,
                workspaceID: UUID(),
                name: "Prepared existing"
            )
            try preparedExistingData.write(
                to: changedSource.appendingPathComponent(changedFilename),
                options: .atomic
            )
            let changedURL = changedDestination.appendingPathComponent(changedFilename)
            try preparedExistingData.write(to: changedURL, options: .atomic)
            let changedCopies = try WorkspaceSessionSidecarMigration.prepareCopies(
                from: changedSource,
                to: changedDestination,
                filenamePrefix: "AgentSession-",
                canonicalWorkspaceID: UUID()
            )
            let changedBatch = WorkspaceSessionSidecarPreparedBatch(
                sourceFolder: changedSource,
                destinationFolder: changedDestination,
                filenamePrefix: "AgentSession-",
                copies: changedCopies
            )
            let interveningData = try sidecarData(
                sessionID: changedSessionID,
                workspaceID: UUID(),
                name: "Changed after prepare"
            )
            try interveningData.write(to: changedURL, options: .atomic)
            XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.commitPreparedBatch(changedBatch)) { error in
                guard case WorkspaceSessionSidecarMigrationError.destinationChanged = error else {
                    return XCTFail("Expected changed existing destination, got \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: changedURL), interveningData)
        }

        private func authoritativeWorkspace(
            _ workspaceID: UUID,
            in runtime: MCPDomainRuntime
        ) async throws -> WorkspaceModel {
            let snapshot = await runtime.workspaceStore.snapshot()
            let authoritative = try XCTUnwrap(snapshot.workspaces.first {
                $0.document.workspaceID == workspaceID
            })
            return try JSONDecoder().decode(
                WorkspaceModel.self,
                from: authoritative.document.documentBytes
            )
        }

        private func writeWorkspace(_ workspace: WorkspaceModel) throws {
            let fileURL = workspaceFileURL(for: workspace)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(workspace).write(to: fileURL, options: .atomic)
        }

        private func workspaceFileURL(for workspace: WorkspaceModel) -> URL {
            storageRoot
                .appendingPathComponent(
                    DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id),
                    isDirectory: true
                )
                .appendingPathComponent("workspace.json")
        }

        private func writeLegacyIndex(_ workspaces: [WorkspaceModel]) throws {
            let entries = workspaces.map {
                WorkspaceIndexEntry(
                    id: $0.id,
                    name: $0.name,
                    customStoragePath: $0.customStoragePath,
                    isSystemWorkspace: $0.isSystemWorkspace,
                    isHiddenInMenus: $0.isHiddenInMenus
                )
            }
            try JSONEncoder().encode(entries).write(
                to: storageRoot.appendingPathComponent("workspacesIndex.json"),
                options: .atomic
            )
        }

        private func legacyIndexEntries() throws -> [WorkspaceIndexEntry] {
            try JSONDecoder().decode(
                [WorkspaceIndexEntry].self,
                from: Data(contentsOf: storageRoot.appendingPathComponent("workspacesIndex.json"))
            )
        }

        private func sidecarWorkspaceDirectory(
            for workspace: WorkspaceModel,
            root: URL
        ) -> URL {
            root.appendingPathComponent(
                WorkspaceDirectoryName.directoryName(name: workspace.name, id: workspace.id),
                isDirectory: true
            )
        }

        private func sidecarData(
            sessionID: UUID,
            workspaceID: UUID,
            name: String
        ) throws -> Data {
            try JSONSerialization.data(
                withJSONObject: [
                    "id": sessionID.uuidString,
                    "workspaceID": workspaceID.uuidString,
                    "name": name
                ],
                options: [.sortedKeys]
            )
        }

        private func makeManager(
            windowID: Int,
            domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient? = nil
        ) -> WorkspaceManagerViewModel {
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let aiQueriesService = AIQueriesService(keyManager: keyManager)
            let fileManager = WorkspaceFilesViewModel()
            let apiSettings = APISettingsViewModel(
                aiQueriesService: aiQueriesService,
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: fileManager,
                apiSettingsViewModel: apiSettings,
                windowID: windowID,
                settingsManager: WindowSettingsManager(windowID: windowID)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: fileManager,
                promptViewModel: prompt,
                domainWorkspaceAuthorityClient: domainWorkspaceAuthorityClient,
                workspaceActivityCoordinator: WorkspaceActivityCoordinator(),
                performInitialWorkspaceActivation: false
            )
            managers.append(manager)
            return manager
        }
    }

    private actor WorkspaceDuplicateCleanupSuspensionGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }
#endif
