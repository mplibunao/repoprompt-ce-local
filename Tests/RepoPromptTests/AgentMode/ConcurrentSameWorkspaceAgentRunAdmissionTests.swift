import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    @MainActor
    final class ConcurrentSameWorkspaceAgentRunAdmissionTests: XCTestCase {
        private var cleanupOperation: (@MainActor () async -> Void)?

        override func setUp() async throws {
            try await super.setUp()
            await AdmissionTestSuiteGate.shared.acquire()
        }

        override func tearDown() async throws {
            if let cleanupOperation {
                await cleanupOperation()
                self.cleanupOperation = nil
            }
            await AdmissionTestSuiteGate.shared.release()
            try await super.tearDown()
        }

        private func trackCleanup(_ operation: @escaping @MainActor () async -> Void) {
            precondition(cleanupOperation == nil)
            cleanupOperation = operation
        }

        func testInitialDefaultPersistenceCompletesBeforeActivation() async throws {
            let (_, storageOverride, runtime) = try makeIsolatedRuntime(
                container: makeTemporaryDirectory(named: "DefaultPersistenceOrdering"),
                profileIdentifier: "default-persistence-ordering"
            )
            try await runtime.start()

            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState(domainRuntime: runtime)
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            let managerPersistenceGate = AdmissionSaveGate()
            let bridgePersistenceGate = AdmissionSaveGate()
            window.workspaceManager.setDefaultWorkspaceCreationWillBeginHandlerForTesting { _ in
                await managerPersistenceGate.enterFirstAndWait()
            }
            window.setDomainWorkspaceDefaultCreationWillBeginHandlerForTesting { _ in
                await bridgePersistenceGate.enterFirstAndWait()
            }
            trackCleanup {
                await managerPersistenceGate.open()
                await bridgePersistenceGate.open()
                window.workspaceManager.setDefaultWorkspaceCreationWillBeginHandlerForTesting(nil)
                window.setDomainWorkspaceDefaultCreationWillBeginHandlerForTesting(nil)
                window.beginClose()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
                _ = await runtime.shutdown()
                storageOverride.restore()
            }

            try await waitUntil("both Default persistence paths to reach their gates") {
                let managerEntered = await managerPersistenceGate.hasEntered()
                let bridgeEntered = await bridgePersistenceGate.hasEntered()
                return managerEntered && bridgeEntered
            }
            let systemWorkspace = try XCTUnwrap(
                window.workspaceManager.workspaces.first(where: \.isSystemWorkspace)
            )
            XCTAssertNil(window.workspaceManager.activeWorkspace)
            let canonicalBeforeActivation = await runtime.workspaceStore.canonicalWorkspaceSnapshot(systemWorkspace.id)
            XCTAssertNil(canonicalBeforeActivation)

            await managerPersistenceGate.open()
            try await waitUntil("manager Default persistence to become canonical") {
                await runtime.workspaceStore.canonicalWorkspaceSnapshot(systemWorkspace.id) != nil
            }
            XCTAssertNil(window.workspaceManager.activeWorkspace)

            await bridgePersistenceGate.open()
            await window.workspaceManager.awaitInitialized()

            XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, systemWorkspace.id)
            let canonicalAfterActivation = await runtime.workspaceStore.canonicalWorkspaceSnapshot(systemWorkspace.id)
            let canonical = try XCTUnwrap(canonicalAfterActivation)
            XCTAssertEqual(canonical.health, .writable)
        }

        func testSixOverlappingAgentRunStartsPersistUniqueIdentitiesAndDispatchProvidersExactlyOnce() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let initialTabIDs = Set(initialTabs.map(\.id))
            let initialActiveTabID = initialWorkspace.activeComposeTabID
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let coordinatorBaseline = coordinator.snapshot()
            let saveGate = AdmissionSaveGate()
            let providerRecorder = AdmissionProviderRecorder(expectedCount: 6)
            fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                savedWorkspaceID,
                _,
                _ in
                guard savedWorkspaceID == workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await saveGate.enterFirstAndWait()
            }
            defer {
                fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            }

            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder,
                validateBeforeProviderDispatch: { pair in
                    let canonicalSnapshot = await fixture.runtime.workspaceStore
                        .canonicalWorkspaceSnapshot(workspaceID)
                    let canonical = try XCTUnwrap(canonicalSnapshot)
                    let canonicalWorkspace = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: canonical.document.documentBytes
                    )
                    guard canonicalWorkspace.composeTabs.containsIdentity(pair) else {
                        throw AdmissionTestError.fixtureSetup(
                            "provider reached dispatch before canonical identity \(pair)"
                        )
                    }
                    let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                        at: fixture.workspaceFileURL,
                        scheduleNormalizationWriteback: false
                    )
                    guard savedWorkspace.composeTabs.containsIdentity(pair) else {
                        throw AdmissionTestError.fixtureSetup(
                            "provider reached dispatch before disk identity \(pair)"
                        )
                    }
                }
            )
            let tasks = (0 ..< 6).map { index in
                Task { @MainActor in
                    try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("overlapping durable admission \(index)"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                }
            }

            do {
                try await waitUntil("first durable admission save to reach the gate") {
                    await saveGate.hasEntered()
                }
                do {
                    try await waitUntil("five same-workspace starts to queue") {
                        coordinator.snapshot().activeAdmissionCount == coordinatorBaseline.activeAdmissionCount + 1
                            && coordinator.waiterCount(for: workspaceID) == 5
                    }
                } catch {
                    throw AdmissionTestError.fixtureSetup(
                        "coordinator did not reach six-way overlap: baseline=\(coordinatorBaseline) current=\(coordinator.snapshot()) workspaceWaiters=\(coordinator.waiterCount(for: workspaceID))"
                    )
                }
                let heldWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertEqual(
                    Set(heldWorkspace.composeTabs.map(\.id)).subtracting(initialTabIDs).count,
                    1,
                    "Queued siblings must not append provisional tabs before acquiring the workspace admission."
                )
                let providerCountWhileSaveBlocked = await providerRecorder.count()
                XCTAssertEqual(
                    providerCountWhileSaveBlocked,
                    0,
                    "No provider may start before the first durable save gate opens."
                )

                await saveGate.open()
                try await waitUntil("all six providers to overlap") {
                    await providerRecorder.count() == 6
                }

                let observations = await providerRecorder.observations()
                let acceptedPairs = observations.map { AdmissionIdentityPair(tabID: $0.tabID, sessionID: $0.sessionID) }
                XCTAssertEqual(observations.count, 6)
                XCTAssertEqual(Set(acceptedPairs).count, 6)
                XCTAssertEqual(Set(observations.compactMap(\.lifecycleIdentity)).count, 6)
                XCTAssertTrue(observations.allSatisfy { $0.lifecycleIdentity?.workspaceID == workspaceID })

                let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertEqual(projectedWorkspace.activeComposeTabID, initialActiveTabID)
                assertExactAdmissionState(
                    in: projectedWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                assertExactAdmissionState(
                    in: fixture.window.promptManager.currentComposeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                for observation in observations {
                    let live = try XCTUnwrap(
                        try fixture.window.agentModeViewModel.authoritativeLiveSession(for: observation.sessionID)
                    )
                    XCTAssertEqual(live.tabID, observation.tabID)
                    XCTAssertEqual(live.activeAgentSessionID, observation.sessionID)
                }

                let canonicalSnapshot = await fixture.runtime.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let canonical = try XCTUnwrap(canonicalSnapshot)
                XCTAssertEqual(canonical.health, .writable)
                let canonicalWorkspace = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: canonical.document.documentBytes
                )
                assertExactAdmissionState(
                    in: canonicalWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                    at: fixture.workspaceFileURL,
                    scheduleNormalizationWriteback: false
                )
                assertExactAdmissionState(
                    in: savedWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )

                await providerRecorder.releaseAll()
                var values: [Value] = []
                for task in tasks {
                    try await values.append(task.value)
                }
                let responsePairs = try values.map { value -> AdmissionIdentityPair in
                    let object = try XCTUnwrap(value.objectValue)
                    let session = try XCTUnwrap(object["session"]?.objectValue)
                    return try AdmissionIdentityPair(
                        tabID: XCTUnwrap(session["context_id"]?.stringValue.flatMap(UUID.init(uuidString:))),
                        sessionID: XCTUnwrap(object["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                    )
                }
                XCTAssertEqual(Set(responsePairs), Set(acceptedPairs))
                let providerAttemptCounts = await providerRecorder.attemptCounts()
                XCTAssertEqual(providerAttemptCounts, Dictionary(
                    uniqueKeysWithValues: acceptedPairs.map { ($0, 1) }
                ))

                await fixture.closeWindowAndRuntime()
                try await fixture.withFreshRuntime(generation: 2) { restarted in
                    let restartedCatalog = await restarted.workspaceStore.snapshot()
                    let restartedSnapshot = await restarted.workspaceStore
                        .canonicalWorkspaceSnapshot(workspaceID)
                    let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                    XCTAssertEqual(restartedCatalog.health, .writable)
                    XCTAssertEqual(restartedWorkspace.health, .writable)
                    let restartedModel = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: restartedWorkspace.document.documentBytes
                    )
                    assertExactAdmissionState(
                        in: restartedModel.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: acceptedPairs
                    )
                }
                XCTAssertEqual(coordinator.snapshot(), coordinatorBaseline)
            } catch {
                await saveGate.open()
                await providerRecorder.releaseAll()
                tasks.forEach { $0.cancel() }
                var taskErrors: [String] = []
                for task in tasks {
                    do {
                        _ = try await task.value
                    } catch {
                        taskErrors.append(String(describing: error))
                    }
                }
                throw AdmissionTestError.fixtureSetup(
                    "\(error); taskErrors=\(taskErrors)"
                )
            }
        }

        func testSecondWindowRefreshesCanonicalAdmissionBeforePersistingItsOwnTarget() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let peer = try await fixture.makePeerWindow()
            let stalePeerWorkspace = try XCTUnwrap(
                peer.workspaceManager.workspace(withID: fixture.workspaceID)
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let coordinatorBaseline = coordinator.snapshot()
            let saveGate = AdmissionSaveGate()
            fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == fixture.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await saveGate.enterFirstAndWait()
            }
            defer {
                fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil)
            }
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let firstService = makeAgentRunStartService(
                window: fixture.window,
                recorder: firstRecorder
            )
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let secondService = makeAgentRunStartService(window: peer, recorder: secondRecorder)
            var peerRefreshObserved = false
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                peerRefreshObserved = true
                XCTAssertEqual(
                    coordinator.snapshot().activeAdmissionCount,
                    coordinatorBaseline.activeAdmissionCount + 1,
                    "The peer refresh must run while its admission lease is active."
                )
                XCTAssertEqual(
                    coordinator.waiterCount(for: workspaceID),
                    0,
                    "The peer must leave the queue before reading canonical state."
                )
                return await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            }
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("first window canonical admission"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            var secondTask: Task<Value, Error>?
            do {
                try await waitUntil("first window admission to hold the workspace lease") {
                    await saveGate.hasEntered()
                }
                XCTAssertFalse(peerRefreshObserved)
                peer.promptManager.loadComposeTabsFromWorkspace(stalePeerWorkspace)

                let queuedTask = Task { @MainActor in
                    try await secondService.execute(args: [
                        "op": .string("start"),
                        "message": .string("second window canonical admission"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                }
                secondTask = queuedTask
                try await waitUntil("peer admission to queue behind the first window") {
                    coordinator.waiterCount(for: fixture.workspaceID) == 1
                }
                XCTAssertFalse(peerRefreshObserved)
                let peerProviderCountWhileQueued = await secondRecorder.count()
                XCTAssertEqual(peerProviderCountWhileQueued, 0)

                await saveGate.open()
                _ = try await firstTask.value
                _ = try await queuedTask.value
            } catch {
                await saveGate.open()
                firstTask.cancel()
                secondTask?.cancel()
                _ = try? await firstTask.value
                if let secondTask {
                    _ = try? await secondTask.value
                }
                throw error
            }

            XCTAssertTrue(peerRefreshObserved)
            let firstObservations = await firstRecorder.observations()
            let firstObservation = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(
                tabID: firstObservation.tabID,
                sessionID: firstObservation.sessionID
            )
            let secondObservations = await secondRecorder.observations()
            let secondObservation = try XCTUnwrap(secondObservations.first)
            let secondPair = AdmissionIdentityPair(
                tabID: secondObservation.tabID,
                sessionID: secondObservation.sessionID
            )

            let firstAttemptCounts = await firstRecorder.attemptCounts()
            let secondAttemptCounts = await secondRecorder.attemptCounts()
            XCTAssertEqual(firstAttemptCounts[firstPair], 1)
            XCTAssertEqual(secondAttemptCounts[secondPair], 1)
            let canonicalSnapshotValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalSnapshot = try XCTUnwrap(canonicalSnapshotValue)
            let canonical = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            XCTAssertTrue(canonical.composeTabs.containsIdentity(firstPair))
            XCTAssertTrue(canonical.composeTabs.containsIdentity(secondPair))
            XCTAssertEqual(Set([firstPair, secondPair]).count, 2)
        }

        func testCanonicalAdmissionRefreshReResolvesWorkspaceAfterReorder() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let staleWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity before peer reorder"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let first = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(tabID: first.tabID, sessionID: first.sessionID)
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            peer.workspaceManager.workspaces[peerIndex] = staleWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(staleWorkspace)

            let gate = AdmissionHandoffGate()
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: peer, recorder: secondRecorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("peer admission after reorder"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            let target = peer.workspaceManager.workspaces.remove(at: peerIndex)
            peer.workspaceManager.workspaces.append(target)
            let unrelatedBefore = Array(peer.workspaceManager.workspaces.dropLast())
            await gate.open()
            _ = try await task.value

            XCTAssertEqual(Array(peer.workspaceManager.workspaces.dropLast()), unrelatedBefore)
            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertTrue(refreshed.composeTabs.containsIdentity(firstPair))
            let secondProviderCount = await secondRecorder.count()
            XCTAssertEqual(secondProviderCount, 1)
        }

        func testCanonicalAdmissionRefreshMergesIntoReplacementWorkspaceAfterAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let staleWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity before local replacement"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let first = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(tabID: first.tabID, sessionID: first.sessionID)
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            peer.workspaceManager.workspaces[peerIndex] = staleWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(staleWorkspace)

            let gate = AdmissionHandoffGate()
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: peer, recorder: secondRecorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("peer admission after replacement"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            let replacementTab = ComposeTabState(name: "Replacement-local tab")
            var replacement = staleWorkspace
            replacement.name = "Replacement-local workspace"
            replacement.composeTabs = [replacementTab]
            replacement.activeComposeTabID = replacementTab.id
            peer.workspaceManager.workspaces[peerIndex] = replacement
            await gate.open()
            _ = try await task.value

            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertEqual(refreshed.name, replacement.name)
            XCTAssertTrue(refreshed.composeTabs.contains { $0.id == replacementTab.id })
            XCTAssertTrue(refreshed.composeTabs.containsIdentity(firstPair))
            let secondProviderCount = await secondRecorder.count()
            XCTAssertEqual(secondProviderCount, 1)
        }

        func testCanonicalAdmissionRefreshRejectsWorkspaceRemovedDuringAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let canonicalBeforeValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalBefore = try XCTUnwrap(canonicalBeforeValue)
            let canonicalModelBefore = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalBefore.document.documentBytes
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let provisionalCountBefore = coordinator.snapshot().provisionalSessionCount
            let gate = AdmissionHandoffGate()
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("removed while reading authority"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            manager.workspaces.removeAll { $0.id == fixture.workspaceID }
            await gate.open()
            do {
                _ = try await task.value
                XCTFail("A removed target must reject before provisional publication.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("disappeared"), String(describing: error))
            }

            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot().provisionalSessionCount, provisionalCountBefore)
            XCTAssertFalse(manager.workspaces.contains { $0.id == fixture.workspaceID })
            let canonicalAfterValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalAfter = try XCTUnwrap(canonicalAfterValue)
            let canonicalModelAfter = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalAfter.document.documentBytes
            )
            // A save scheduled before the removal can still rewrite chat selection, expanded folders,
            // or save timestamps. Those writes are unrelated to admission, so compare only the persisted
            // agent identity the refusal must leave unchanged.
            XCTAssertEqual(canonicalModelAfter.id, canonicalModelBefore.id)
            XCTAssertEqual(canonicalModelAfter.composeTabs.map(\.id), canonicalModelBefore.composeTabs.map(\.id))
            XCTAssertEqual(
                canonicalModelAfter.composeTabs.map(\.activeAgentSessionID),
                canonicalModelBefore.composeTabs.map(\.activeAgentSessionID)
            )
            XCTAssertEqual(
                canonicalModelAfter.composeTabs.map(\.isPinned),
                canonicalModelBefore.composeTabs.map(\.isPinned)
            )
            XCTAssertEqual(canonicalModelAfter.activeComposeTabID, canonicalModelBefore.activeComposeTabID)
            XCTAssertEqual(
                canonicalModelAfter.stashedTabs.map(\.tab.id),
                canonicalModelBefore.stashedTabs.map(\.tab.id)
            )
            XCTAssertEqual(
                canonicalModelAfter.stashedTabs.map(\.tab.activeAgentSessionID),
                canonicalModelBefore.stashedTabs.map(\.tab.activeAgentSessionID)
            )
            XCTAssertEqual(
                canonicalModelAfter.stashedTabs.map(\.tab.isPinned),
                canonicalModelBefore.stashedTabs.map(\.tab.isPinned)
            )
        }

        func testCanonicalAdmissionRefreshHonorsCancellationDuringAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let workspaceBefore = try XCTUnwrap(manager.workspace(withID: fixture.workspaceID))
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let provisionalCountBefore = coordinator.snapshot().provisionalSessionCount
            let gate = AdmissionHandoffGate()
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("cancelled while reading authority"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            task.cancel()
            await gate.open()
            do {
                _ = try await task.value
                XCTFail("Cancellation during canonical refresh must prevent admission.")
            } catch is CancellationError {}

            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot().provisionalSessionCount, provisionalCountBefore)
            let workspaceAfter = try XCTUnwrap(manager.workspace(withID: fixture.workspaceID))
            XCTAssertEqual(workspaceAfter.composeTabs.map(\.id), workspaceBefore.composeTabs.map(\.id))
            XCTAssertEqual(
                workspaceAfter.composeTabs.map(\.activeAgentSessionID),
                workspaceBefore.composeTabs.map(\.activeAgentSessionID)
            )
            XCTAssertEqual(workspaceAfter.stashedTabs, workspaceBefore.stashedTabs)
        }

        func testCanonicalAdmissionRefreshReconcilesStashedIdentityBeforeCreatingUniqueTab() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let stalePeerWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity moved to stash"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let firstObservation = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(
                tabID: firstObservation.tabID,
                sessionID: firstObservation.sessionID
            )
            let canonicalValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalSnapshot = try XCTUnwrap(canonicalValue)
            var canonical = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            let movedIndex = try XCTUnwrap(canonical.composeTabs.firstIndex { $0.id == firstPair.tabID })
            let moved = canonical.composeTabs.remove(at: movedIndex)
            canonical.stashedTabs.append(StashedTab(tab: moved))
            if canonical.activeComposeTabID == moved.id {
                canonical.activeComposeTabID = canonical.composeTabs.first?.id
            }
            let stashedSnapshot = try WorkspaceManagerViewModel.replacingWorkspaceProjectionForTesting(
                canonical,
                in: canonicalSnapshot
            )
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex {
                $0.id == fixture.workspaceID
            })
            peer.workspaceManager.workspaces[peerIndex] = stalePeerWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(stalePeerWorkspace)
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { _ in
                stashedSnapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }

            let peerRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: peer, recorder: peerRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("new tab after stashed identity refresh"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])

            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertTrue(refreshed.stashedTabs.map(\.tab).containsIdentity(firstPair))
            XCTAssertFalse(refreshed.composeTabs.containsIdentity(firstPair))
            let allTabIDs = refreshed.composeTabs.map(\.id) + refreshed.stashedTabs.map(\.tab.id)
            XCTAssertEqual(Set(allTabIDs).count, allTabIDs.count)
            let peerProviderCount = await peerRecorder.count()
            XCTAssertEqual(peerProviderCount, 1)
        }

        func testAgentRunRefusalUsesReasonSpecificRetryGuidance() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let canonicalValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonical = try XCTUnwrap(canonicalValue)
            let workspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            let nonCanonical = try WorkspaceManagerViewModel.replacingWorkspaceProjectionForTesting(
                workspace,
                in: canonical,
                health: .degradedReadOnly(reason: "admission test")
            )
            let unsaved = try WorkspaceManagerViewModel.replacingWorkspaceProjectionForTesting(
                workspace,
                in: canonical,
                revisions: DomainRevisionState(
                    workingRevision: canonical.revisions.workingRevision + 1,
                    savedRevision: canonical.revisions.savedRevision,
                    dirtyRevision: canonical.revisions.workingRevision + 1
                )
            )
            let persistentGuidance = "Inspect the workspace state or the existing session instead of retrying this call."
            let transientGuidance = "Retry this call after the workspace finishes saving."
            let cases: [(DomainWorkspaceSnapshot?, AgentAdmissionRefusalReason, String)] = [
                (nil, .canonicalWorkspaceUnavailable, persistentGuidance),
                (nonCanonical, .nonCanonicalWorkspaceState, persistentGuidance),
                (unsaved, .unsavedWorkspaceChanges, transientGuidance)
            ]
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let service = makeAgentRunStartService(window: fixture.window, recorder: recorder)
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }

            for (snapshot, reason, expectedGuidance) in cases {
                manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { _ in snapshot }
                do {
                    _ = try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("canonical health refusal"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                    XCTFail("Canonical health failure must reject Agent admission.")
                } catch {
                    XCTAssertTrue(
                        error.localizedDescription.contains("(reason: \(reason.rawValue))"),
                        error.localizedDescription
                    )
                    XCTAssertTrue(
                        error.localizedDescription.contains(expectedGuidance),
                        error.localizedDescription
                    )
                    let rejectedGuidance = reason == .unsavedWorkspaceChanges
                        ? persistentGuidance
                        : transientGuidance
                    XCTAssertFalse(
                        error.localizedDescription.contains(rejectedGuidance),
                        error.localizedDescription
                    )
                }
            }

            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 0)
        }

        func testAgentRunStartDuringLaunchRestoreIsRefusedUntilTheRestoreSettles() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            let leaseHold = AdmissionSaveGate()
            let restoreHold = AdmissionSaveGate()
            let window = fixture.window
            let manager = window.workspaceManager
            let windowStates = WindowStatesManager.shared
            trackCleanup {
                await leaseHold.open()
                await restoreHold.open()
                manager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting(nil)
                manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
                if windowStates.isRestoreSessionLoadPending {
                    windowStates.finishRestoreSessionLoadForTesting(entries: [])
                }
                await fixture.cleanup()
            }
            let restoredWorkspace = try XCTUnwrap(manager.activeWorkspace)
            let systemWorkspace = try XCTUnwrap(manager.workspaces.first(where: \.isSystemWorkspace))
            // A relaunched window registers on the system workspace while the saved window
            // session is still loading.
            let resetResult = await manager.switchWorkspace(
                to: systemWorkspace,
                saveState: false,
                reason: "launchRestoreAdmission.reset"
            )
            XCTAssertTrue(resetResult.didSwitch, resetResult.message ?? "")
            try await waitUntil("Agent Mode to handle the reset") {
                !window.agentModeViewModel.hasPendingWorkspaceSwitchDiscard
            }
            windowStates.beginRestoreSessionLoadForTesting()

            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let service = makeAgentRunStartService(window: window, recorder: recorder)
            let startArgs: [String: Value] = [
                "op": .string("start"),
                "message": .string("start during launch restore"),
                "detach": .bool(true),
                "timeout": .int(0)
            ]
            func assertStartRefusedAsSwitchInFlight(_ phase: String) async {
                do {
                    let admitted = try await service.execute(args: startArgs)
                    XCTFail("agent_run start was admitted \(phase): \(admitted)")
                } catch let MCPError.invalidParams(message) {
                    XCTAssertEqual(
                        message,
                        AgentRunMCPToolService.workspaceSwitchPendingStartRejectionMessage,
                        phase
                    )
                } catch {
                    XCTFail("Expected the retryable switch rejection \(phase), got \(error)")
                }
            }

            await assertStartRefusedAsSwitchInFlight("before the saved window session loaded")

            // Hold the restore twice: before its switch begins, where only the window's restore
            // entry refuses a start, and after the restored workspace became active, which is
            // where an admitted run would later be discarded by Agent Mode's switch teardown.
            manager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting { workspaceID in
                guard workspaceID == restoredWorkspace.id else { return }
                await leaseHold.enterFirstAndWait()
            }
            manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                guard workspaceID == restoredWorkspace.id else { return }
                await restoreHold.enterFirstAndWait()
            }
            guard windowStates.allWindows.map(\.windowID) == [window.windowID] else {
                return XCTFail("The loaded session hands its entry to the first registered window, which must be this one.")
            }
            windowStates.finishRestoreSessionLoadForTesting(entries: [
                makeRestoreEntry(workspaceID: restoredWorkspace.id, workspaceName: restoredWorkspace.name)
            ])
            try await waitUntil("the restore to hold before its switch begins") {
                await leaseHold.hasEntered()
            }
            XCTAssertFalse(manager.isSwitchingWorkspace)
            await assertStartRefusedAsSwitchInFlight("before the restore's switch began")
            await leaseHold.open()
            try await waitUntil("the restore to hold with its workspace active") {
                await restoreHold.hasEntered()
            }
            XCTAssertEqual(manager.activeWorkspaceID, restoredWorkspace.id)

            await assertStartRefusedAsSwitchInFlight("while the restore was switching the window")
            let providerCountDuringRestore = await recorder.count()
            XCTAssertEqual(providerCountDuringRestore, 0)

            await restoreHold.open()

            // A caller retries on the retryable rejection; once Agent Mode has handled the
            // restored workspace, the start is admitted and the restore no longer discards it.
            var unexpectedError: Error?
            try await waitUntil("a start to be admitted after the restore settles") {
                do {
                    _ = try await service.execute(args: startArgs)
                    return true
                } catch let MCPError.invalidParams(message)
                    where message == AgentRunMCPToolService.workspaceSwitchPendingStartRejectionMessage
                {
                    return false
                } catch {
                    unexpectedError = error
                    return true
                }
            }
            XCTAssertNil(unexpectedError)
            XCTAssertEqual(manager.activeWorkspaceID, restoredWorkspace.id)
            let admittedRuns = await recorder.observations()
            XCTAssertEqual(admittedRuns.count, 1)
            let admittedTabID = try XCTUnwrap(admittedRuns.first?.tabID)
            XCTAssertNotNil(window.agentModeViewModel.session(for: admittedTabID, createIfNeeded: false))
        }

        func testStartGateRefusesWhileASwitchIsPendingOnASettledWindow() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            let window = fixture.window
            let manager = window.workspaceManager
            manager.registerSwitchSessionProvider(ConfirmationRequiringSwitchSessionProvider())
            let systemWorkspace = manager.workspaces.first(where: \.isSystemWorkspace)
            let manualSwitch = Task { () -> WorkspaceSwitchResult? in
                guard let systemWorkspace else { return nil }
                return await manager.requestWorkspaceSwitch(to: systemWorkspace, saveState: false)
            }
            trackCleanup {
                manualSwitch.cancel()
                if let confirmation = manager.pendingSwitchConfirmation {
                    manager.resolveSwitchConfirmation(id: confirmation.id, allow: false)
                }
                _ = await manualSwitch.value
                await fixture.cleanup()
            }
            // Agent Mode handles the fixture's own activation first, so below only the switch
            // under test refuses starts.
            try await waitUntil("Agent Mode to handle the fixture's activation") {
                !window.agentModeViewModel.hasPendingWorkspaceSwitchDiscard
            }

            // A manual switch waiting at its confirmation dialog.
            try await waitUntil("the manual switch to ask for confirmation") {
                manager.pendingSwitchConfirmation != nil
            }
            XCTAssertThrowsError(try AgentRunMCPToolService.requireSettledWorkspaceForStart(in: window))
            let confirmation = try XCTUnwrap(manager.pendingSwitchConfirmation)
            manager.resolveSwitchConfirmation(id: confirmation.id, allow: false)
            let declinedSwitch = await manualSwitch.value
            XCTAssertEqual(declinedSwitch?.didSwitch, false)

            // A switch notification Agent Mode hasn't handled. The window still has a workspace,
            // so this handler returns without discarding.
            let unhandled = window.agentModeViewModel.test_receiveWorkspaceSwitchNotification(nil)
            XCTAssertThrowsError(try AgentRunMCPToolService.requireSettledWorkspaceForStart(in: window))
            await window.agentModeViewModel.test_handleWorkspaceSwitch(nil, owner: unhandled)
            XCTAssertNoThrow(try AgentRunMCPToolService.requireSettledWorkspaceForStart(in: window))
        }

        func testPendingSwitchDiscardLastsUntilTheLatestNotificationIsHandled() async {
            let viewModel = AgentModeViewModel(
                testWindowID: 10801,
                codexControllerFactory: { _, _, _, _, _, _ in
                    StartupTestCodexController(gatesStartup: false)
                }
            )
            XCTAssertFalse(viewModel.hasPendingWorkspaceSwitchDiscard)

            // Each notification's handler runs in its own task, so handlers can finish in any order.
            let first = viewModel.test_receiveWorkspaceSwitchNotification(nil)
            XCTAssertTrue(viewModel.hasPendingWorkspaceSwitchDiscard)
            let second = viewModel.test_receiveWorkspaceSwitchNotification(nil)
            let latest = viewModel.test_receiveWorkspaceSwitchNotification(nil)
            await viewModel.test_handleWorkspaceSwitch(nil, owner: first)
            XCTAssertTrue(
                viewModel.hasPendingWorkspaceSwitchDiscard,
                "a superseded handler settled a newer notification"
            )
            await viewModel.test_handleWorkspaceSwitch(nil, owner: latest)
            XCTAssertFalse(
                viewModel.hasPendingWorkspaceSwitchDiscard,
                "the latest notification's handler finished without settling it"
            )
            await viewModel.test_handleWorkspaceSwitch(nil, owner: second)
            XCTAssertFalse(
                viewModel.hasPendingWorkspaceSwitchDiscard,
                "a superseded handler that finished late reopened the pending discard"
            )
        }

        func testRestoreEntryStaysInFlightUntilItsRestoreFinishes() async throws {
            let (_, storageOverride, runtime) = try makeIsolatedRuntime(
                container: makeTemporaryDirectory(named: "RestoreEntryInFlight"),
                profileIdentifier: "restore-entry-in-flight"
            )
            try await runtime.start()
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState(domainRuntime: runtime)
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            trackCleanup {
                window.beginClose()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
                _ = await runtime.shutdown()
                storageOverride.restore()
            }
            // A launch restore can hand a window its entry before the window's workspace manager
            // has initialized, and a later entry replaces one that hasn't been applied yet.
            guard !window.workspaceManager.isInitialized else {
                return XCTFail("The workspace manager initialized before the restore entries were handed over.")
            }
            XCTAssertFalse(window.isWorkspaceRestoreInFlight)
            var replacedEntryCompletions = 0
            var restoreFinished = false
            window.applyWindowRestoreEntry(makeRestoreEntry(workspaceID: UUID())) { replacedEntryCompletions += 1 }
            window.applyWindowRestoreEntry(makeRestoreEntry(workspaceID: UUID())) { restoreFinished = true }
            XCTAssertEqual(replacedEntryCompletions, 1)
            XCTAssertTrue(window.isWorkspaceRestoreInFlight, "the replacing entry was not counted")

            await window.workspaceManager.awaitInitialized()
            try await waitUntil("the replacing entry's restore to finish") { restoreFinished }
            XCTAssertFalse(window.isWorkspaceRestoreInFlight, "the finished restore was still counted")
        }

        func testCanonicalAdmissionRefreshRejectsDuplicateTabIDWithoutMutationOrDispatch() async throws {
            let (_, storageOverride, runtime) = try makeIsolatedRuntime(
                container: makeTemporaryDirectory(named: "MalformedCanonicalIdentity"),
                profileIdentifier: "malformed-canonical-admission"
            )
            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -882)
            // The full-window fixture runs Oracle chat-session writers and switches to the workspace,
            // which schedules saves this test never awaits, so the whole-model comparison below would
            // depend on their timing. The manager-only fixture has no Oracle and never activates the
            // target, so background saves, which resolve the active workspace, cannot reach it.
            let manager = makeManagerFixture(
                coordinator: WorkspaceAgentAdmissionCoordinator(),
                domainWorkspaceAuthorityClient: authority
            ).manager
            trackCleanup {
                manager.prepareForWindowClose()
                _ = await runtime.shutdown()
                storageOverride.restore()
            }
            try await runtime.start()

            var tab = ComposeTabState(name: "Admission")
            tab.activeChatSessionID = UUID()
            let workspace = WorkspaceModel(
                name: "Malformed canonical admission",
                repoPaths: [],
                composeTabs: [tab],
                activeComposeTabID: tab.id
            )
            let workspaceFileURL = manager.workspaceFileURL(for: workspace)
            try await createCommittedWorkspace(workspace, authority: authority, fileURL: workspaceFileURL)
            let canonicalValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
            let canonicalSnapshot = try XCTUnwrap(canonicalValue)
            // Admission refuses an unhealthy or unsaved snapshot before it checks tab identity, so the
            // malformed copy below must inherit a writable, saved state.
            guard canonicalSnapshot.health == .writable, canonicalSnapshot.revisions.dirtyRevision == nil else {
                throw AdmissionTestError.fixtureSetup("canonical workspace was not writable and saved")
            }
            manager.workspaces = [workspace]
            guard manager.activeWorkspaceID != workspace.id else {
                throw AdmissionTestError.fixtureSetup("target workspace became active during setup")
            }
            let workspaceBefore = try XCTUnwrap(manager.workspace(withID: workspace.id))
            var malformed = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            // The canonical tab carries an agent identity the local tab lacks, so a refresh that wrote
            // to the local model before refusing would fail the whole-model comparison below.
            var duplicate = try XCTUnwrap(malformed.composeTabs.first)
            duplicate.activeAgentSessionID = UUID()
            malformed.composeTabs[0] = duplicate
            malformed.stashedTabs.append(StashedTab(tab: duplicate))
            let malformedSnapshot = try WorkspaceManagerViewModel.replacingWorkspaceProjectionForTesting(
                malformed,
                in: canonicalSnapshot
            )
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { _ in malformedSnapshot }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            var operationRan = false

            do {
                try await manager.withAgentSessionAdmission(
                    workspaceID: workspace.id,
                    admissionID: UUID(),
                    refreshCanonicalState: true
                ) {
                    operationRan = true
                }
                XCTFail("Malformed canonical tab identity must reject admission.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("(reason: tab_identity_mismatch)"))
                XCTAssertTrue(
                    error.localizedDescription.contains(
                        "Inspect the workspace state or the existing session instead of retrying this call."
                    )
                )
            }

            XCTAssertFalse(operationRan)
            XCTAssertEqual(manager.workspace(withID: workspace.id), workspaceBefore)
            XCTAssertNil(
                manager.activeWorkspaceID,
                "A workspace-list reload from another manager activated a workspace; that is not an admission mutation."
            )
        }

        func testCanonicalAdmissionRefreshReportsLocalComposeAndStashDuplicateAsLocalState() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let canonicalValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalSnapshot = try XCTUnwrap(canonicalValue)
            let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex {
                $0.id == fixture.workspaceID
            })
            var local = manager.workspaces[workspaceIndex]
            let duplicate = ComposeTabState(name: "Local compose-and-stash duplicate")
            local.composeTabs.append(duplicate)
            local.stashedTabs.append(StashedTab(tab: duplicate))
            manager.workspaces[workspaceIndex] = local
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { _ in canonicalSnapshot }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            var operationRan = false

            do {
                try await manager.withAgentSessionAdmission(
                    workspaceID: fixture.workspaceID,
                    admissionID: UUID(),
                    refreshCanonicalState: true
                ) {
                    operationRan = true
                }
                XCTFail("A local compose-and-stash duplicate must reject admission.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("(reason: local_tab_identity_conflict)"))
                XCTAssertTrue(
                    error.localizedDescription.contains(
                        "The in-memory workspace contains the same tab identity in both compose and stash."
                    )
                )
                XCTAssertFalse(
                    error.localizedDescription.contains("The canonical workspace contains conflicting tab identities."),
                    error.localizedDescription
                )
                XCTAssertTrue(
                    error.localizedDescription.contains(
                        "Inspect the workspace state or the existing session instead of retrying this call."
                    )
                )
            }

            XCTAssertFalse(operationRan)
        }

        func testRetainedRecoveryKeepsPeerProvisionalFenceUntilRecoveryTerminates() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let workspaceID = fixture.workspaceID
            let sessionID = UUID()
            let initiatingOwnerID = UUID()
            let recoveryID = UUID()
            let gate = AdmissionHandoffGate()
            XCTAssertTrue(coordinator.reserveProvisionalSession(
                workspaceID: workspaceID,
                sessionID: sessionID,
                ownerID: initiatingOwnerID
            ))
            fixture.window.workspaceManager.retainProvisionalAgentAdmissionRecovery(
                recoveryID: recoveryID,
                workspaceID: workspaceID,
                sessionID: sessionID,
                reservationOwnerID: recoveryID
            ) {
                await gate.enterAndWait()
                return .complete(.localOnly)
            }
            await gate.waitUntilEntered()

            coordinator.releaseProvisionalSession(
                workspaceID: workspaceID,
                sessionID: sessionID,
                ownerID: initiatingOwnerID
            )
            XCTAssertTrue(peer.workspaceManager.hasActiveProvisionalAgentSession(
                workspaceID: workspaceID,
                sessionID: sessionID
            ))
            XCTAssertEqual(coordinator.snapshot().retainedRecoveryCount, baseline.retainedRecoveryCount + 1)

            await gate.open()
            try await waitUntil("retained recovery to release the process-shared reservation") {
                let snapshot = coordinator.snapshot()
                return snapshot.retainedRecoveryCount == baseline.retainedRecoveryCount
                    && snapshot.provisionalSessionCount == baseline.provisionalSessionCount
            }
            XCTAssertFalse(peer.workspaceManager.hasActiveProvisionalAgentSession(
                workspaceID: workspaceID,
                sessionID: sessionID
            ))
        }

        /// A start can fail while its new tab is in front. The tab that comes next has to show its own files, and
        /// nothing may store the removed tab's files in it.
        func testFailedStartShowsTheNextTabWithItsOwnFiles() async throws {
            let start = try await makeFailingStart()
            start.duringRecovery { start.manager.publishActiveComposeTabSnapshot() }
            try await start.fail(expecting: start.next)
        }

        func testFailedStartKeepsATabOpenedDuringTheRecovery() async throws {
            let start = try await makeFailingStart()
            start.duringRecovery { await start.prompts.switchComposeTab(start.other.id) }
            try await start.fail(expecting: start.other)
        }

        func testFailedStartKeepsATabOpenedWhileTheNextOneLoads() async throws {
            let start = try await makeFailingStart()
            var hasSwitched = false
            start.manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { tabID in
                guard tabID == start.next.id, !hasSwitched else { return }
                hasSwitched = true
                await start.prompts.switchComposeTab(start.other.id)
            }
            try await start.fail(expecting: start.other)
            XCTAssertTrue(hasSwitched)
        }

        /// Clicking the next tab starts another load of it and ends the first one early. Its files aren't shown yet
        /// then, so leaving the tab must not store what the file view shows.
        func testFailedStartKeepsTheNextTabsFilesIfItIsClickedWhileItLoads() async throws {
            let start = try await makeFailingStart()
            var click: Task<Void, Never>?
            var isLoadingAfterClick = false, hasRecoveryEnded = false
            start.manager.setComposeTabFastStateDidApplyHandlerForTesting { tabID in
                guard tabID == start.next.id, click == nil else { return }
                click = Task { await start.prompts.switchComposeTab(tabID) }
                let isLoadingAgain = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) { isLoadingAfterClick }
                XCTAssertTrue(isLoadingAgain)
            }
            start.manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { tabID in
                guard tabID == start.next.id, !isLoadingAfterClick else { return }
                isLoadingAfterClick = true
                // The click ended the recovery's load early, and the recovery doesn't load the tab again.
                let hasFirstLoadEnded = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) { hasRecoveryEnded }
                XCTAssertTrue(hasFirstLoadEnded)
                XCTAssertTrue(start.prompts.isSwitchingComposeTab)
                await start.prompts.switchComposeTab(start.other.id)
            }
            try await start.fail(expecting: start.other) {
                hasRecoveryEnded = true
                await click?.value
            }
            XCTAssertTrue(isLoadingAfterClick)
        }

        /// The switch to the agent's tab can still be running when the start fails. It must not go on in the next tab.
        func testFailedStartStopsTheSwitchToItsTab() async throws {
            let start = try await makeFailingStart()
            let gate = AdmissionHandoffGate()
            var isLoading = false
            start.manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { tabID in
                guard tabID == start.target.tabID else { return }
                isLoading = true
                await gate.enterAndWait()
            }
            let limit = Task {
                try? await Task.sleep(for: .seconds(10))
                await gate.open()
            }
            defer { limit.cancel() }
            let runningSwitch = Task { await start.prompts.switchComposeTab(start.target.tabID) }
            try await waitUntil("the agent's tab to load") { isLoading }
            try await start.fail(expecting: start.next) {
                await gate.open()
                await runningSwitch.value
            }
        }

        func testFailedStartShowsTheFilesOfASessionThatTookTheTabOver() async throws {
            let start = try await makeFailingStart()
            start.duringRecovery { await self.letAnotherSessionTakeTheTab(of: start) }
            try await start.fail(expecting: start.successor)
        }

        func testFailedStartInTheBackgroundShowsTheFilesOfASessionThatTookTheTabOver() async throws {
            let start = try await makeFailingStart(in: .newTabInBackground)
            start.duringRecovery { await self.letAnotherSessionTakeTheTab(of: start) }
            try await start.fail(expecting: start.successor)
        }

        /// The start used the tab that was in front, so the tab in front doesn't change.
        func testFailedStartInAnOpenTabShowsTheFilesOfASessionThatTookItOver() async throws {
            let start = try await makeFailingStart(in: .tabInFront)
            start.duringRecovery {
                // A delayed snapshot would store the old files as this window's own change. The load ends this.
                start.manager.setSnapshotsSuspended(true, forTabID: start.target.tabID)
                await self.letAnotherSessionTakeTheTab(of: start)
                let hasItsFiles = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                    start.manager.composeTab(with: start.target.tabID)?.selection == start.successor.selection
                }
                XCTAssertTrue(hasItsFiles)
            }
            try await start.fail(expecting: start.successor)
        }

        func testFailedStartInAnOpenTabKeepsItsUnsavedFilesWhenASessionTakesItOver() async throws {
            let start = try await makeFailingStart(in: .tabInFront)
            var tab = try XCTUnwrap(start.manager.composeTab(with: start.target.tabID))
            tab.selection = start.next.selection
            start.manager.updateComposeTab(tab)
            await start.manager.applyComposeTabState(tab)
            start.duringRecovery { await self.letAnotherSessionTakeTheTab(of: start) }
            var expected = start.successor
            expected.selection = tab.selection
            try await start.fail(expecting: expected)
        }

        func testFailedStartShowsAnotherTabIfTheNextOneIsClosedInAnotherWindow() async throws {
            let start = try await makeFailingStart(nextWasShown: true)
            start.duringRecovery { await self.closeTheNextTabInAnotherWindow(start) }
            try await start.fail(expecting: start.other, closed: start.next)
        }

        func testFailedStartShowsAnotherTabIfTheNextOneIsClosedWhileItLoads() async throws {
            let start = try await makeFailingStart(nextWasShown: true)
            start.manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { tabID in
                guard tabID == start.next.id else { return }
                await self.closeTheNextTabInAnotherWindow(start)
            }
            try await start.fail(expecting: start.other, closed: start.next)
        }

        /// A clicked tab is in front before the file view shows its files. The next click stores the tab in front, and
        /// must not store the files of the tab before it.
        func testClickingWhileATabLoadsKeepsItsFiles() async throws {
            let start = try await makeFailingStart(in: .newTabInBackground)
            defer { start.manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting(nil) }
            for (label, clickedTab) in [("the same tab", start.next.id), ("a third tab", start.target.tabID)] {
                start.manager.updateComposeTab(start.next)
                var hasClicked = false
                start.manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { tabID in
                    guard tabID == start.next.id, !hasClicked else { return }
                    hasClicked = true
                    await start.prompts.switchComposeTab(clickedTab)
                }
                await start.prompts.switchComposeTab(start.next.id)
                XCTAssertTrue(hasClicked, label)
                XCTAssertEqual(start.manager.activeWorkspace?.activeComposeTabID, clickedTab, label)
                await start.prompts.switchComposeTab(start.other.id)
                for original in [start.next, start.other] {
                    let tab = start.manager.composeTab(with: original.id)
                    start.assertOwnFiles(in: tab, of: original, "\(original.name), \(label)")
                }
                let shownFiles = start.fixture.window.workspaceFilesViewModel.selectedFiles.map(\.fullPath)
                XCTAssertEqual(shownFiles, start.other.selection.selectedPaths, label)
            }
        }

        /// The files of the next tab are shown before its tokens are counted. A change in that time is the user's own.
        func testFailedStartKeepsAFileSelectedDuringTheTokenCount() async throws {
            let start = try await makeFailingStart()
            let files = start.fixture.window.workspaceFilesViewModel
            let selection = StoredSelection(
                selectedPaths: start.next.selection.selectedPaths + start.other.selection.selectedPaths
            )
            start.prompts.tokenCountingViewModel.setBeforeTokenCalculationForTesting {
                guard start.prompts.activeComposeTabID == start.next.id,
                      files.selectedFiles.map(\.fullPath) == start.next.selection.selectedPaths
                else { return }
                XCTAssertTrue(start.prompts.isSwitchingComposeTab)
                await files.findFiles(atPaths: start.other.selection.selectedPaths).values.first?.setIsChecked(true)
                await start.prompts.switchComposeTab(start.other.id)
            }
            defer { start.prompts.tokenCountingViewModel.setBeforeTokenCalculationForTesting(nil) }
            var next = start.next
            next.selection = selection
            let expected = FailingStart(
                fixture: start.fixture, target: start.target, other: start.other, next: next, successor: start.successor
            )
            try await expected.fail(expecting: start.other)
        }

        /// A click can't cancel the load that follows closing a tab. That load can wait for a file while another tab
        /// is loaded, and must not go on in there.
        func testAnOlderLoadLeavesTheFilesOfAClickedTabAlone() async throws {
            let start = try await makeFailingStart(in: .newTabInBackground)
            let (manager, prompts, files) = (start.manager, start.prompts, start.fixture.window.workspaceFilesViewModel)
            let folder = try XCTUnwrap(start.successor.expandedFolders.first)
            var next = start.next
            next.selection = StoredSelection(selectedPaths: next.selection.selectedPaths + [folder + "/missing.txt"])
            manager.updateComposeTab(next)
            var clicked = try XCTUnwrap(manager.composeTab(with: start.target.tabID))
            let path = try XCTUnwrap(start.other.selection.selectedPaths.first)
            clicked.selection = StoredSelection(selectedPaths: [path], slices: [path: [LineRange(start: 1, end: 1)]])
            clicked.expandedFolders = start.successor.expandedFolders
            manager.updateComposeTab(clicked)

            // While the file store is held, the lookup of the missing file waits.
            let store = files.workspaceFileContextStore
            let hold = StoreActorHold()
            let limit = Task {
                try? await Task.sleep(for: .seconds(10))
                hold.release()
            }
            defer {
                hold.release()
                limit.cancel()
            }
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let root = try XCTUnwrap(roots.first { $0.fullPath == folder })
            await store.setExactFileDiskPathProbeHandlerForTesting { hold.enterAndBlockUntilReleased() }
            try "held".write(toFile: folder + "/held.txt", atomically: true, encoding: .utf8)
            let holding = Task { _ = try? await store.materializeCatalogFileAfterDiskWrite(rootID: root.id, relativePath: "held.txt") }
            try await waitUntil("the file store to be held") { hold.hasEntered }
            let closing = Task { _ = await prompts.closeComposeTab(start.other.id) }
            try await waitUntil("the next tab's folders") { files.snapshotExpandedFolderFullPaths().contains(next.expandedFolders[0]) }
            let click = Task { await prompts.switchComposeTab(clicked.id) }
            try await waitUntil("the clicked tab's files") { files.snapshotSelection() == clicked.selection }
            hold.release()
            await holding.value
            await closing.value
            await click.value
            await store.setExactFileDiskPathProbeHandlerForTesting(nil)

            XCTAssertEqual(files.snapshotSelection(), clicked.selection)
            manager.publishActiveComposeTabSnapshot()
            let stored = try XCTUnwrap(manager.composeTab(with: clicked.id))
            XCTAssertEqual(stored.selection, clicked.selection)
            XCTAssertEqual(stored.expandedFolders.filter { !$0.hasSuffix("/_git_data") }, clicked.expandedFolders)
        }

        func testOpeningAnotherWorkspaceDuringATabSwitchEndsTheSwitch() async throws {
            let tabs = [ComposeTabState(name: "First"), ComposeTabState(name: "Second")]
            let fixture = try await DurableAgentAdmissionFixture.make(tabs: tabs)
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let another = try XCTUnwrap(manager.workspaces.first { $0.isSystemWorkspace && $0.id != fixture.workspaceID })
            manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { tabID in
                guard tabID == tabs[1].id else { return }
                _ = await manager.switchWorkspace(to: another, saveState: false, reason: "duringTabSwitch")
            }
            defer { manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting(nil) }
            await fixture.window.promptManager.switchComposeTab(tabs[1].id)
            XCTAssertEqual(manager.activeWorkspaceID, another.id)
            XCTAssertFalse(fixture.window.promptManager.isSwitchingComposeTab)
        }

        func testFailedStartShowsTheFilesOfASessionThatTookTheTabOverBeforeTheRecovery() async throws {
            let start = try await makeFailingStart()
            await letAnotherSessionTakeTheTab(of: start)
            try await start.fail(expecting: start.successor)
        }

        /// The other window saves the tab as the one in front, so this window goes to it.
        private func letAnotherSessionTakeTheTab(of start: FailingStart) async {
            await saveInAnotherWindow(start) { workspace in
                workspace.composeTabs.removeAll { $0.id == start.successor.id }
                workspace.composeTabs.append(start.successor)
                workspace.activeComposeTabID = start.successor.id
            }
        }

        private func closeTheNextTabInAnotherWindow(_ start: FailingStart) async {
            await saveInAnotherWindow(start) { workspace in
                workspace.composeTabs.removeAll { $0.id == start.next.id }
                workspace.activeComposeTabID = start.other.id
            }
            let isClosedHere = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                start.manager.composeTab(with: start.next.id) == nil
            }
            XCTAssertTrue(isClosedHere)
        }

        private func saveInAnotherWindow(_ start: FailingStart, _ change: (inout WorkspaceModel) -> Void) async {
            do {
                let fixture = start.fixture
                // This window's own save can come first. The other writer then starts over with the newer version.
                for _ in 0 ..< 5 {
                    let current = try await runtimeWorkspace(fixture.workspaceID, in: fixture.runtime)
                    var workspace = current.model
                    change(&workspace)
                    let saved = try await otherWriter(on: fixture.runtime).save(
                        workspace,
                        fileURL: fixture.workspaceFileURL,
                        expectedWorkspaceRevision: current.snapshot.revisions.workingRevision,
                        expectedContentDigest: nil
                    )
                    if saved.errorCode == .stateConflict {
                        continue
                    }
                    XCTAssertEqual(saved.disposition, .applied)
                    return
                }
                XCTFail("The other window's save was refused five times")
            } catch {
                XCTFail("The other window's save failed: \(error)")
            }
        }

        /// An agent start that is about to fail, in a workspace with two tabs. Each tab has its own file selected
        /// and its own folder open.
        @MainActor
        private struct FailingStart {
            let fixture: DurableAgentAdmissionFixture
            let target: AgentModeViewModel.MCPSessionTarget
            let other: ComposeTabState
            let next: ComposeTabState
            /// The tab of another window's session, with the ID of the agent's tab.
            let successor: ComposeTabState
            private let recovery = Recovery()

            @MainActor
            private final class Recovery {
                var hasStepLeft = false
            }

            var manager: WorkspaceManagerViewModel {
                fixture.window.workspaceManager
            }

            var prompts: PromptViewModel {
                fixture.window.promptManager
            }

            /// `step` runs once the agent's tab is gone.
            func duringRecovery(_ step: @escaping @MainActor () async -> Void) {
                recovery.hasStepLeft = true
                manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting { _, _ in
                    await step()
                    recovery.hasStepLeft = false
                    return true
                }
            }

            /// Checks that a tab still has its own files and open folders.
            func assertOwnFiles(in tab: ComposeTabState?, of original: ComposeTabState, _ label: String) {
                XCTAssertEqual(tab?.selection.selectedPaths, original.selection.selectedPaths, label)
                // The app opens this folder by itself some time after it has loaded a workspace.
                let openFolders = tab?.expandedFolders.filter { !$0.hasSuffix("/_git_data") }
                XCTAssertEqual(openFolders, original.expandedFolders, label)
            }

            /// Fails the start and checks that `tabInFront` shows its own state, and that each tab keeps its own
            /// after the next save.
            func fail(
                expecting tabInFront: ComposeTabState,
                closed: ComposeTabState? = nil,
                afterwards: @MainActor () async -> Void = {}
            ) async throws {
                let files = fixture.window.workspaceFilesViewModel
                defer {
                    manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting(nil)
                    manager.setComposeTabFastStateDidApplyHandlerForTesting(nil)
                    manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting(nil)
                }

                let result = await fixture.window.agentModeViewModel.mcpDiscardSessionTarget(target)
                await afterwards()

                XCTAssertEqual(result, .complete)
                XCTAssertFalse(recovery.hasStepLeft, "the recovery had nothing to save, so it skipped the step")
                XCTAssertEqual(manager.activeWorkspace?.activeComposeTabID, tabInFront.id)
                XCTAssertEqual(files.selectedFiles.map(\.fullPath), tabInFront.selection.selectedPaths)
                XCTAssertEqual(prompts.promptText, tabInFront.promptText)
                XCTAssertFalse(prompts.isSwitchingComposeTab)
                manager.publishActiveComposeTabSnapshot()
                // Each load saves too, and a save gives up if the workspace changes twice in the meantime.
                let isSaved = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                    await manager.pollAndSaveStateWithOutcomeAsync(
                        workspaceID: fixture.workspaceID,
                        source: WorkspaceSaveSource("failedStartOrdinarySave")
                    ).acceptedForLifecycleAdmission
                }
                XCTAssertTrue(isSaved)
                let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                    at: fixture.workspaceFileURL,
                    scheduleNormalizationWriteback: false
                )
                for (place, workspace) in try [("app", XCTUnwrap(manager.activeWorkspace)), ("file", saved)] {
                    XCTAssertFalse(workspace.composeTabs.contains { $0.id == closed?.id }, place)
                    for original in [other, next, tabInFront] where original.id != closed?.id {
                        let tab = workspace.composeTabs.first { $0.id == original.id }
                        let label = "\(original.name) tab, \(place)"
                        assertOwnFiles(in: tab, of: original, label)
                        XCTAssertEqual(tab?.contextOverrides, original.contextOverrides, label)
                        XCTAssertEqual(tab?.promptText, original.promptText, label)
                    }
                }
            }
        }

        private enum StartPlace { case newTabInFront, newTabInBackground, tabInFront }

        private func makeFailingStart(
            in place: StartPlace = .newTabInFront,
            nextWasShown: Bool = false
        ) async throws -> FailingStart {
            let root = try makeTemporaryDirectory(named: "FailedStart")
            // Each tab has a root folder of its own open, because the file view loads subfolders only later.
            func makeTab(_ name: String) throws -> ComposeTabState {
                let folder = root.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("\(name).txt")
                try name.write(to: file, atomically: true, encoding: .utf8)
                return ComposeTabState(
                    name: name,
                    selection: StoredSelection(selectedPaths: [file.path]),
                    expandedFolders: [folder.path],
                    promptText: "\(name) prompt",
                    contextOverrides: ContextBuilderOverrides(useOverridePrompt: true, overridePromptText: "\(name) override")
                )
            }
            let (other, next, agent) = try (makeTab("other"), makeTab("next"), makeTab("agent"))
            var successor = try makeTab("successor")
            // The agent's tab goes to the end, so the last of the two tabs comes after it.
            let fixture = try await DurableAgentAdmissionFixture.make(
                repoPaths: [other, next, agent, successor].flatMap(\.expandedFolders),
                tabs: [other, next]
            )
            trackCleanup {
                await fixture.cleanup()
                try? FileManager.default.removeItem(at: root)
            }
            let manager = fixture.window.workspaceManager
            if nextWasShown {
                // The app links a chat to a tab when it's first shown. Until that's saved, it counts as this
                // window's change, and a merge keeps the tab.
                await fixture.window.promptManager.switchComposeTab(next.id)
                try await waitUntil("a chat for the next tab") {
                    manager.composeTab(with: next.id)?.activeChatSessionID != nil
                }
                await fixture.window.promptManager.switchComposeTab(other.id)
            }
            // Loading the workspace opens other folders in the tab in front.
            manager.updateComposeTab(other)
            await manager.applyComposeTabState(other)
            func saveEverything() async throws {
                try await waitUntil("a save with nothing left to do") {
                    if case .notRequired = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: fixture.workspaceID) {
                        true
                    } else {
                        false
                    }
                }
            }
            if nextWasShown {
                try await saveEverything()
            }
            // The app refuses a start while one of its own saves is running.
            var started: AgentModeViewModel.MCPSessionTarget?
            try await waitUntil("the start") {
                started = try? await fixture.window.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                    tabID: place == .tabInFront ? other.id : nil,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: "Starting",
                    expectedWorkspaceID: fixture.workspaceID
                )
                return started != nil
            }
            let target = try XCTUnwrap(started)
            successor.id = target.tabID
            successor.activeAgentSessionID = UUID()
            if place == .tabInFront {
                // The app can open a folder of its own in this tab, which would count as this window's change.
                successor.expandedFolders = other.expandedFolders
            }
            if place == .newTabInFront {
                await fixture.window.promptManager.switchComposeTab(target.tabID)
                var agentTab = try XCTUnwrap(manager.composeTab(with: target.tabID))
                agentTab.selection = agent.selection
                agentTab.expandedFolders = agent.expandedFolders
                agentTab.contextOverrides = agent.contextOverrides
                manager.updateComposeTab(agentTab)
                await manager.applyComposeTabState(agentTab)
            }
            // The agent's tab has to be in the file. Otherwise the recovery can have nothing to save, and it skips the
            // step of a test.
            try await saveEverything()
            let shownFiles = fixture.window.workspaceFilesViewModel.selectedFiles.map(\.name)
            XCTAssertEqual(shownFiles, [place == .newTabInFront ? "agent.txt" : "other.txt"])
            return FailingStart(
                fixture: fixture, target: target, other: place == .tabInFront ? next : other, next: next, successor: successor
            )
        }

        func testSecondWindowCannotStartPublishedProvisionalSessionBeforeAcceptance() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let peer = try await fixture.makePeerWindow()
            let providerGate = AdmissionHandoffGate()
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            var provisionalPair: AdmissionIdentityPair?
            let firstService = makeAgentRunStartService(
                window: fixture.window,
                recorder: firstRecorder,
                validateBeforeProviderDispatch: { pair in
                    provisionalPair = pair
                    await providerGate.enterAndWait()
                }
            )
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("publish provisional cross-window target"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await providerGate.waitUntilEntered()
            let pair = try XCTUnwrap(provisionalPair)

            let publishedSnapshotValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let publishedSnapshot = try XCTUnwrap(publishedSnapshotValue)
            let publishedWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: publishedSnapshot.document.documentBytes
            )
            XCTAssertTrue(publishedWorkspace.composeTabs.containsIdentity(pair))
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex {
                $0.id == fixture.workspaceID
            })
            peer.workspaceManager.workspaces[peerIndex] = publishedWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(publishedWorkspace)

            XCTAssertNil(
                try peer.agentModeViewModel.mcpSettledLiveSessionForStop(sessionID: pair.sessionID),
                "A peer must not stop a durably published session while its shared reservation is active."
            )

            do {
                _ = try await peer.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                    tabID: pair.tabID,
                    sessionID: pair.sessionID,
                    createIfNeeded: true,
                    sessionName: nil,
                    expectedWorkspaceID: fixture.workspaceID
                )
                XCTFail("A second window must not resolve another window's provisional target.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("still provisional in another window"),
                    "Unexpected provisional-fence error: \(error)"
                )
            }
            let providerCountBeforeAcceptance = await firstRecorder.count()
            XCTAssertEqual(providerCountBeforeAcceptance, 0)

            await providerGate.open()
            _ = try await firstTask.value
            let firstAttemptCounts = await firstRecorder.attemptCounts()
            XCTAssertEqual(firstAttemptCounts[pair], 1)

            let accepted = try await peer.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                tabID: pair.tabID,
                sessionID: pair.sessionID,
                createIfNeeded: true,
                sessionName: nil,
                expectedWorkspaceID: fixture.workspaceID
            )
            XCTAssertEqual(accepted.tabID, pair.tabID)
            XCTAssertEqual(accepted.sessionID, pair.sessionID)
            XCTAssertNil(accepted.recoveryClaim)
            let stoppable = try XCTUnwrap(
                try peer.agentModeViewModel.mcpSettledLiveSessionForStop(sessionID: pair.sessionID)
            )
            XCTAssertEqual(stoppable.tabID, pair.tabID)
        }

        func testAgentAdmissionsForDistinctDurableWorkspacesOverlap() async throws {
            let fixture = try await DistinctDurableAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let first = fixture.first
            let second = fixture.second
            let initialTabsByWorkspace = try Dictionary(uniqueKeysWithValues: [first, second].map { context in
                try (
                    context.workspaceID,
                    XCTUnwrap(context.window.workspaceManager.activeWorkspace).composeTabs
                )
            })
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let firstGate = AdmissionSaveGate()
            let secondGate = AdmissionSaveGate()
            let providerRecorder = AdmissionProviderRecorder(expectedCount: 2)
            first.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == first.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await firstGate.enterFirstAndWait()
            }
            second.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == second.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await secondGate.enterFirstAndWait()
            }
            defer {
                first.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                second.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            }
            let firstService = makeAgentRunStartService(
                window: first.window,
                recorder: providerRecorder
            )
            let secondService = makeAgentRunStartService(
                window: second.window,
                recorder: providerRecorder
            )
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("distinct workspace A"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            let secondTask = Task { @MainActor in
                try await secondService.execute(args: [
                    "op": .string("start"),
                    "message": .string("distinct workspace B"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }

            do {
                try await waitUntil("workspace A admission save to block") {
                    await firstGate.hasEntered()
                }
                try await waitUntil("workspace B admission save to overlap workspace A") {
                    await secondGate.hasEntered()
                }
                XCTAssertEqual(
                    coordinator.snapshot(),
                    .init(
                        activeAdmissionCount: baseline.activeAdmissionCount + 2,
                        waiterCount: baseline.waiterCount,
                        trackedWorkspaceCount: baseline.trackedWorkspaceCount + 2,
                        provisionalSessionCount: baseline.provisionalSessionCount + 2,
                        retainedRecoveryCount: baseline.retainedRecoveryCount
                    )
                )

                await firstGate.open()
                await secondGate.open()
                try await waitUntil("both distinct-workspace providers to overlap") {
                    await providerRecorder.count() == 2
                }
                let observations = await providerRecorder.observations()
                XCTAssertEqual(
                    Set(observations.compactMap { $0.lifecycleIdentity?.workspaceID }),
                    Set([first.workspaceID, second.workspaceID])
                )
                let observationsByWorkspace = Dictionary(
                    uniqueKeysWithValues: observations.compactMap { observation in
                        observation.lifecycleIdentity.map { ($0.workspaceID, observation) }
                    }
                )
                for context in [first, second] {
                    let observation = try XCTUnwrap(observationsByWorkspace[context.workspaceID])
                    let pair = AdmissionIdentityPair(
                        tabID: observation.tabID,
                        sessionID: observation.sessionID
                    )
                    let initialTabs = try XCTUnwrap(initialTabsByWorkspace[context.workspaceID])
                    let projected = try XCTUnwrap(context.window.workspaceManager.activeWorkspace)
                    assertExactAdmissionState(
                        in: projected.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    assertExactAdmissionState(
                        in: context.window.promptManager.currentComposeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    let canonicalSnapshot = await context.runtime.workspaceStore
                        .canonicalWorkspaceSnapshot(context.workspaceID)
                    let canonical = try XCTUnwrap(canonicalSnapshot)
                    let canonicalWorkspace = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: canonical.document.documentBytes
                    )
                    assertExactAdmissionState(
                        in: canonicalWorkspace.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                        at: context.workspaceFileURL,
                        scheduleNormalizationWriteback: false
                    )
                    assertExactAdmissionState(
                        in: saved.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                }

                await providerRecorder.releaseAll()
                let firstValue = try await firstTask.value
                let secondValue = try await secondTask.value
                let responseIDs = Set([firstValue, secondValue].compactMap {
                    $0.objectValue?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
                })
                XCTAssertEqual(responseIDs, Set(observations.map(\.sessionID)))
                XCTAssertEqual(coordinator.snapshot(), baseline)

                await fixture.closeWindowsAndRuntime()
                for context in [first, second] {
                    try await fixture.withFreshRuntime(for: context, generation: 2) { restarted in
                        let observation = try XCTUnwrap(observationsByWorkspace[context.workspaceID])
                        let pair = AdmissionIdentityPair(
                            tabID: observation.tabID,
                            sessionID: observation.sessionID
                        )
                        let initialTabs = try XCTUnwrap(initialTabsByWorkspace[context.workspaceID])
                        let restartedSnapshot = await restarted.workspaceStore
                            .canonicalWorkspaceSnapshot(context.workspaceID)
                        let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                        let restartedModel = try JSONDecoder().decode(
                            WorkspaceModel.self,
                            from: restartedWorkspace.document.documentBytes
                        )
                        assertExactAdmissionState(
                            in: restartedModel.composeTabs,
                            initialTabs: initialTabs,
                            acceptedPairs: [pair]
                        )
                    }
                }
            } catch {
                await firstGate.open()
                await secondGate.open()
                await providerRecorder.releaseAll()
                firstTask.cancel()
                secondTask.cancel()
                var taskErrors: [String] = []
                for task in [firstTask, secondTask] {
                    do {
                        _ = try await task.value
                    } catch {
                        taskErrors.append(String(describing: error))
                    }
                }
                throw AdmissionTestError.fixtureSetup(
                    "\(error); taskErrors=\(taskErrors)"
                )
            }
        }

        func testTypedAdmissionRejectionLeavesNoIdentityAcrossRestartAndDispatchesNoProvider() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let initialTabIDs = Set(initialTabs.map(\.id))
            let provisionalIdentity = ProvisionalAdmissionIdentityRecorder()
            let beforeSaveToken = fixture.window.workspaceManager.addBeforeSaveListener { workspace in
                guard workspace.id == workspaceID,
                      let tab = workspace.composeTabs.first(where: {
                          !initialTabIDs.contains($0.id) && $0.activeAgentSessionID != nil
                      }), let sessionID = tab.activeAgentSessionID
                else { return }
                provisionalIdentity.record(.init(tabID: tab.id, sessionID: sessionID))
            }
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let lifecycleEvents = AdmissionLifecycleEventRecorder()
            AgentSessionLifecycleAuthority.setEventObserverForTesting { lifecycleEvents.record($0) }
            fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(
                .rejected(
                    reason: "authority_revision_conflict",
                    category: .authorityRevisionConflict
                )
            )
            defer {
                fixture.window.workspaceManager.removeBeforeSaveListener(beforeSaveToken)
                fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
                AgentSessionLifecycleAuthority.setEventObserverForTesting(nil)
            }
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )

            do {
                _ = try await service.execute(args: [
                    "op": .string("start"),
                    "message": .string("reject this durable admission"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
                XCTFail("A typed authority conflict must reject before provider dispatch.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("workspace binding was not durably accepted"),
                    error.localizedDescription
                )
            }

            let rejectionEvent = try XCTUnwrap(lifecycleEvents.snapshot().last { event in
                event.caller == .agentRunStart
                    && event.decision == .rejected
                    && event.reason == AgentSessionLifecycleAuthority.RejectionReason
                    .workspacePersistenceRejected.rawValue
            })
            XCTAssertEqual(
                rejectionEvent.workspaceSaveResult,
                WorkspacePersistenceFailureCategory.authorityRevisionConflict.rawValue
            )
            XCTAssertEqual(
                WorkspacePersistenceFailureCategory.classify(reason: rejectionEvent.workspaceSaveResult),
                .authorityRevisionConflict
            )

            let rejectedPair = try XCTUnwrap(provisionalIdentity.value())
            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(projectedWorkspace.composeTabs.containsIdentity(rejectedPair))
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(fixture.window.promptManager.currentComposeTabs.containsIdentity(rejectedPair))
            XCTAssertNil(
                try fixture.window.agentModeViewModel.authoritativeLiveSession(
                    for: rejectedPair.sessionID
                )
            )

            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            let canonicalWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            XCTAssertEqual(canonical.health, .writable)
            assertExactAdmissionState(
                in: canonicalWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(canonicalWorkspace.composeTabs.containsIdentity(rejectedPair))
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            assertExactAdmissionState(
                in: savedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(savedWorkspace.composeTabs.containsIdentity(rejectedPair))

            fixture.window.workspaceManager.removeBeforeSaveListener(beforeSaveToken)
            fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
            await fixture.closeWindowAndRuntime()
            try await fixture.withFreshRuntime(generation: 2) { restarted in
                let restartedSnapshot = await restarted.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                XCTAssertEqual(restartedWorkspace.health, .writable)
                let restartedModel = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: restartedWorkspace.document.documentBytes
                )
                assertExactAdmissionState(
                    in: restartedModel.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: []
                )
                XCTAssertFalse(restartedModel.composeTabs.containsIdentity(rejectedPair))
            }
        }

        /// Each edit interrupts its own attempt to save the start, so only a third attempt can store all three.
        func testAStartIsSavedTogetherWithTwoEditsThatInterruptItsSave() async throws {
            let open = ComposeTabState(name: "Open")
            let fixture = try await DurableAgentAdmissionFixture.make(tabs: [ComposeTabState(name: "Front"), open])
            let manager = fixture.window.workspaceManager
            trackCleanup {
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                await fixture.cleanup()
            }
            for (label, targetTabID) in [("a start in a new tab", nil), ("a start in an open tab", open.id)] {
                let chatID = UUID()
                let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
                let service = makeAgentRunStartService(
                    window: fixture.window,
                    recorder: recorder,
                    targetTabID: targetTabID,
                    validateBeforeProviderDispatch: { pair in
                        if let targetTabID {
                            XCTAssertEqual(pair.tabID, targetTabID, "\(label): its tab")
                        }
                        for (place, workspace) in try await self.storedWorkspaces(of: fixture) {
                            let tabs = workspace.composeTabs
                            XCTAssertTrue(tabs.containsIdentity(pair), "\(label): the session in \(place)")
                            let edited = tabs.first { $0.id == open.id }
                            XCTAssertEqual(edited?.activeChatSessionID, chatID, "\(label): the chat in \(place)")
                            XCTAssertEqual(edited?.promptText, label, "\(label): the prompt in \(place)")
                        }
                    }
                )
                let attempts = try await editDuringEachSaveAttempt(of: fixture) { attempt in
                    if attempt == 1 {
                        manager.setActiveChatSessionID(chatID, forTabID: open.id)
                    } else if attempt == 2, var tab = manager.composeTab(with: open.id) {
                        tab.promptText = label
                        manager.updateComposeTabStoredOnly(tab)
                    }
                }

                do {
                    _ = try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string(label),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                } catch {
                    XCTFail("\(label): \(error)")
                }
                XCTAssertEqual(attempts.retriesLeft, [2, 1, 0], "\(label): the retries left in each attempt")
                let dispatches = await recorder.count()
                XCTAssertEqual(dispatches, 1, "\(label): the dispatches")
            }
        }

        func testAStartIsRefusedIfAnEditInterruptsEveryAttemptToSaveIt() async throws {
            let tabs = [ComposeTabState(name: "Front"), ComposeTabState(name: "Open")]
            let fixture = try await DurableAgentAdmissionFixture.make(tabs: tabs)
            let manager = fixture.window.workspaceManager
            trackCleanup {
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                await fixture.cleanup()
            }
            for (label, targetTabID) in [("a start in a new tab", nil), ("a start in an open tab", tabs[1].id)] {
                let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
                let service = makeAgentRunStartService(window: fixture.window, recorder: recorder, targetTabID: targetTabID)
                let attempts = try await editDuringEachSaveAttempt(of: fixture) { _ in
                    manager.markWorkspaceDirty(workspaceID: fixture.workspaceID)
                }

                do {
                    _ = try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string(label),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                    XCTFail("\(label) was accepted")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("No provider was started"), "\(label): \(error)")
                }
                XCTAssertEqual(attempts.retriesLeft, [2, 1, 0], "\(label): the retries left in each attempt")
                let dispatches = await recorder.count()
                XCTAssertEqual(dispatches, 0, "\(label): the dispatches")
                let shown = try XCTUnwrap(manager.activeWorkspace)
                for (place, workspace) in try await storedWorkspaces(of: fixture) + [("the window", shown)] {
                    XCTAssertEqual(workspace.composeTabs.map(\.id), tabs.map(\.id), "\(label): the tabs in \(place)")
                    XCTAssertEqual(workspace.composeTabs.compactMap(\.activeAgentSessionID), [], "\(label): the sessions in \(place)")
                }
            }
        }

        func testQueuedAgentRunCancellationMutatesNoDurableStateAndDispatchesNoProvider() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            defer { holder.release() }
            let startTask = Task { @MainActor in
                try await service.execute(args: [
                    "op": .string("start"),
                    "message": .string("cancel while queued"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            do {
                try await waitUntil("agent_run.start to queue behind the workspace holder") {
                    coordinator.waiterCount(for: workspaceID) == 1
                }
            } catch {
                let queuePhaseError = error
                startTask.cancel()
                holder.release()
                do {
                    _ = try await startTask.value
                } catch {}
                throw queuePhaseError
            }
            startTask.cancel()
            do {
                _ = try await startTask.value
                XCTFail("A queued cancelled start must throw CancellationError.")
            } catch is CancellationError {}
            holder.release()

            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot(), baseline)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            let canonicalWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            assertExactAdmissionState(
                in: canonicalWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            assertExactAdmissionState(
                in: savedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )

            await fixture.closeWindowAndRuntime()
            try await fixture.withFreshRuntime(generation: 2) { restarted in
                let restartedSnapshot = await restarted.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                let restartedModel = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: restartedWorkspace.document.documentBytes
                )
                assertExactAdmissionState(
                    in: restartedModel.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: []
                )
            }
        }

        func testUnexpectedQueuePhaseFailureCancelsAndJoinsAgentRunStartBeforeRethrowingOriginalError() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            defer { holder.release() }
            let terminationProbe = AdmissionStartTaskTerminationProbe()
            let startTask = Task { @MainActor in
                do {
                    let value = try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("unexpected queue-phase failure"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                    await terminationProbe.recordTermination()
                    return value
                } catch {
                    await terminationProbe.recordTermination()
                    throw error
                }
            }
            let sentinelID = UUID()

            do {
                do {
                    try await waitUntil("agent_run.start to queue before an unexpected queue-phase failure") {
                        coordinator.waiterCount(for: workspaceID) == 1
                    }
                    throw AdmissionTestError.queuePhaseSentinel(sentinelID)
                } catch {
                    let queuePhaseError = error
                    startTask.cancel()
                    holder.release()
                    do {
                        _ = try await startTask.value
                    } catch {}
                    throw queuePhaseError
                }
            } catch let AdmissionTestError.queuePhaseSentinel(observedID) {
                XCTAssertEqual(observedID, sentinelID)
            }

            let terminationCount = await terminationProbe.terminationCount()
            XCTAssertEqual(terminationCount, 1)
            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot(), baseline)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
        }

        func testSameWorkspaceAdmissionsAcquireInFIFOOrderAndTeardownEmpty() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holderID = UUID()
            let queuedIDs = (0 ..< 5).map { _ in UUID() }
            let recorder = AdmissionOrderRecorder()

            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: holderID
            )
            var queuedTasks: [Task<UUID, Error>] = []
            for (index, admissionID) in queuedIDs.enumerated() {
                queuedTasks.append(Task {
                    let lease = try await coordinator.acquire(
                        workspaceID: workspaceID,
                        admissionID: admissionID
                    )
                    await recorder.append(admissionID)
                    lease.release()
                    return admissionID
                })
                try await waitUntil("waiter \(index + 1) to enqueue") {
                    coordinator.waiterCount(for: workspaceID) == index + 1
                }
            }

            XCTAssertEqual(coordinator.activeCount(for: workspaceID), 1)
            XCTAssertTrue(holder.release())
            XCTAssertFalse(holder.release(), "Lease release must be idempotent.")
            for (task, expectedID) in zip(queuedTasks, queuedIDs) {
                let admittedID = try await task.value
                XCTAssertEqual(admittedID, expectedID)
            }

            let recordedOrder = await recorder.values()
            XCTAssertEqual(recordedOrder, queuedIDs)
            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testQueuedCancellationNeverAcquiresAndLeavesNoCoordinatorState() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let cancelledID = UUID()
            let cancelledTask = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: cancelledID
                )
            }
            try await waitUntil("cancelled waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }

            cancelledTask.cancel()
            do {
                _ = try await cancelledTask.value
                XCTFail("A cancelled queued admission must not acquire a lease.")
            } catch is CancellationError {}

            XCTAssertEqual(coordinator.waiterCount(for: workspaceID), 0)
            holder.release()
            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
        }

        func testCancellingFirstQueuedWaiterPreservesNextWaiterHandoff() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let waiterA = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: UUID()
                )
            }
            try await waitUntil("first waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }
            let waiterB = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: UUID()
                )
            }
            try await waitUntil("both waiters to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 2
            }

            waiterA.cancel()
            do {
                _ = try await waiterA.value
                XCTFail("The cancelled first waiter must not acquire a lease.")
            } catch is CancellationError {}

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 1,
                    waiterCount: 1,
                    trackedWorkspaceCount: 1,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
            holder.release()
            let waiterBLease = try await waiterB.value
            waiterBLease.release()
            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testCancellationAfterHandoffReleasesBeforeReturning() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let handoffGate = AdmissionHandoffGate()
            let handedOffID = UUID()
            coordinator.setDidResumeAfterHandoffHandlerForTesting { _, admissionID in
                guard admissionID == handedOffID else { return }
                await handoffGate.enterAndWait()
            }
            defer {
                coordinator.setDidResumeAfterHandoffHandlerForTesting(nil)
                Task { await handoffGate.open() }
            }

            let handedOffTask = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: handedOffID
                )
            }
            try await waitUntil("handoff waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }
            holder.release()
            await handoffGate.waitUntilEntered()
            handedOffTask.cancel()
            await handoffGate.open()

            do {
                _ = try await handedOffTask.value
                XCTFail("Cancellation after handoff must reject the acquisition.")
            } catch is CancellationError {}

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testDistinctWorkspaceAdmissionsOverlap() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceA = UUID()
            let workspaceB = UUID()

            let leaseA = try await coordinator.acquire(
                workspaceID: workspaceA,
                admissionID: UUID()
            )
            let leaseB = try await coordinator.acquire(
                workspaceID: workspaceB,
                admissionID: UUID()
            )

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 2,
                    waiterCount: 0,
                    trackedWorkspaceCount: 2,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
            leaseA.release()
            leaseB.release()
            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
        }

        func testManagerAdmissionHelperReleasesLeaseWhenOperationThrows() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let fixture = makeManagerFixture(coordinator: coordinator)
            defer { fixture.manager.prepareForWindowClose() }

            do {
                _ = try await fixture.manager.withAgentSessionAdmission(
                    workspaceID: UUID(),
                    admissionID: UUID()
                ) {
                    throw AdmissionTestError.expected
                }
                XCTFail("The controlled operation must throw.")
            } catch AdmissionTestError.expected {}

            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
        }

        func testSaveRetriesOnceThenPersistsNewestState() async throws {
            let root = try makeTemporaryDirectory(named: "RetrySuccess")
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = makePersistentWorkspaceFixture(root: root)
            defer {
                fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                fixture.manager.prepareForWindowClose()
            }
            fixture.manager.resetWorkspaceSaveDiagnosticsForTesting()
            fixture.manager.markWorkspaceDirty()
            fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                remainingRetryCount in
                guard remainingRetryCount == 1 else { return }
                await MainActor.run {
                    guard let index = fixture.manager.workspaces.firstIndex(where: {
                        $0.id == workspaceID
                    }) else { return }
                    fixture.manager.workspaces[index].currentPromptText = "newest state"
                    fixture.manager.markWorkspaceDirty()
                }
            }

            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspace.id,
                source: WorkspaceSaveSource("ordinarySaveTest")
            )

            guard case .persisted = outcome else {
                return XCTFail("The one allowed recapture must persist: \(outcome)")
            }
            XCTAssertEqual(
                fixture.manager.workspaceSaveDiagnosticsForTesting(
                    workspaceID: fixture.workspace.id
                ).attemptCount,
                2
            )
            let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.manager.workspaceFileURL(for: fixture.workspace),
                scheduleNormalizationWriteback: false
            )
            XCTAssertEqual(saved.currentPromptText, "newest state")
        }

        func testSaveReportsLocalRetryExhaustionAfterTwoAttempts() async throws {
            let root = try makeTemporaryDirectory(named: "RetryExhaustion")
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = makePersistentWorkspaceFixture(root: root)
            defer {
                fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                fixture.manager.prepareForWindowClose()
            }
            fixture.manager.resetWorkspaceSaveDiagnosticsForTesting()
            fixture.manager.markWorkspaceDirty()
            fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                await MainActor.run {
                    guard let index = fixture.manager.workspaces.firstIndex(where: {
                        $0.id == workspaceID
                    }) else { return }
                    var workspace = fixture.manager.workspaces[index]
                    workspace.currentPromptText = (workspace.currentPromptText ?? "") + "x"
                    fixture.manager.workspaces[index] = workspace
                    fixture.manager.markWorkspaceDirty()
                }
            }

            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspace.id,
                source: WorkspaceSaveSource("ordinarySaveTest")
            )

            XCTAssertEqual(
                outcome,
                .rejected(
                    reason: "workspace_save_failed",
                    category: .localSavePreparationRetryExhausted
                )
            )
            XCTAssertEqual(
                outcome.normalizedFailureCategory,
                .localSavePreparationRetryExhausted
            )
            XCTAssertEqual(
                fixture.manager.workspaceSaveDiagnosticsForTesting(
                    workspaceID: fixture.workspace.id
                ).attemptCount,
                2
            )
            XCTAssertNil(
                fixture.manager.debugLastSavedVersionForWorkspace(fixture.workspace.id)
            )
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.manager.workspaceFileURL(for: fixture.workspace).path
            ))
        }

        func testNormalizedFailureLeavesRemainDistinct() {
            let reasonCases: [(String, WorkspacePersistenceFailureCategory)] = [
                ("local_save_retry_exhausted", .localSavePreparationRetryExhausted),
                ("authority_revision_conflict", .authorityRevisionConflict),
                ("authority_external_conflict", .authorityExternalConflict),
                ("workspace_not_writable", .authorityReadOnly),
                ("lock_timed_out", .lockTimedOut),
                ("cancelled", .cancelled),
                ("persistence_failure", .persistenceFailure),
                ("workspace_changed", .workspaceChanged),
                ("durability_uncertain", .durabilityUncertain)
            ]
            XCTAssertEqual(Set(reasonCases.map(\.1)).count, reasonCases.count)
            for (reason, expected) in reasonCases {
                XCTAssertEqual(
                    WorkspacePersistenceOutcome.rejected(reason: reason)
                        .normalizedFailureCategory,
                    expected
                )
            }

            let domainCases: [(DomainCommandErrorCode, WorkspacePersistenceFailureCategory)] = [
                (.stateConflict, .authorityRevisionConflict),
                (.workspaceExternalConflict, .authorityExternalConflict),
                (.runtimeReadOnlyDegraded, .authorityReadOnly),
                (.workspaceReadOnlyDegraded, .authorityReadOnly),
                (.lockTimedOut, .lockTimedOut),
                (.cancelled, .cancelled),
                (.workspaceUnavailable, .workspaceChanged),
                (.persistenceFailure, .persistenceFailure)
            ]
            for (domainCode, expected) in domainCases {
                XCTAssertEqual(
                    WorkspacePersistenceFailureCategory.classify(
                        domainErrorCode: domainCode
                    ),
                    expected
                )
            }
        }

        /// Waits until nothing is left to save, then runs `edit` in each attempt to save the fixture's workspace.
        /// At that point the attempt has read the workspace, but hasn't checked yet that it is still the same.
        /// The returned attempts include those of other saves. Only an agent start begins with two retries left.
        private func editDuringEachSaveAttempt(
            of fixture: DurableAgentAdmissionFixture,
            _ edit: @escaping @MainActor (_ attempt: Int) -> Void
        ) async throws -> AdmissionSaveAttempts {
            let manager = fixture.window.workspaceManager
            let attempts = AdmissionSaveAttempts()
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            await manager.waitForSaves()
            try await waitForACleanVersion(manager)
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, retriesLeft in
                guard workspaceID == fixture.workspaceID else { return }
                await MainActor.run {
                    attempts.retriesLeft.append(retriesLeft)
                    edit(attempts.retriesLeft.count)
                }
            }
            return attempts
        }

        private func storedWorkspaces(
            of fixture: DurableAgentAdmissionFixture
        ) async throws -> [(place: String, workspace: WorkspaceModel)] {
            try await [
                ("the runtime", runtimeWorkspace(fixture.workspaceID, in: fixture.runtime).model),
                ("the file", savedWorkspace(at: fixture.workspaceFileURL))
            ]
        }

        private func makeAgentRunStartService(
            window: WindowState,
            recorder: AdmissionProviderRecorder,
            targetTabID: UUID? = nil,
            validateBeforeProviderDispatch: ((AdmissionIdentityPair) async throws -> Void)? = nil
        ) -> AgentRunMCPToolService {
            var service = AgentRunMCPToolService(
                toolName: MCPWindowToolName.agentRun,
                captureRequestMetadata: {
                    MCPServerViewModel.RequestMetadata(
                        connectionID: nil,
                        clientName: "same-workspace-admission-test",
                        windowID: window.windowID
                    )
                },
                requireTargetWindow: { window },
                resolveRequestedTabID: { _ in targetTabID },
                resolveSpawnParentSourceTabID: { _ in nil },
                callingAgent: { _ in nil },
                withHeartbeat: { _, _, _, _, operation in try await operation() },
                startRun: { target, _, _, agentModeVM, agentRaw, modelRaw, reasoningEffortRaw, _, _, _, _ in
                    let sessionID = try XCTUnwrap(target.sessionID)
                    let pair = AdmissionIdentityPair(tabID: target.tabID, sessionID: sessionID)
                    try await validateBeforeProviderDispatch?(pair)
                    try await recorder.recordAndWait(
                        .init(
                            tabID: target.tabID,
                            sessionID: sessionID,
                            lifecycleIdentity: target.lifecycleIdentity
                        )
                    )
                    let session = agentModeVM.session(for: target.tabID)
                    return AgentExternalMCPRunStarter.StartOutcome(
                        snapshot: AgentRunMCPSnapshot(
                            sessionID: sessionID,
                            tabID: target.tabID,
                            sessionName: "Concurrent admission",
                            agentRaw: agentRaw,
                            agentDisplayName: agentRaw.flatMap { AgentProviderKind(rawValue: $0)?.displayName },
                            modelRaw: modelRaw,
                            reasoningEffortRaw: reasoningEffortRaw,
                            status: .running,
                            statusText: "Provider admitted",
                            latestAssistantPreview: nil,
                            interaction: nil,
                            transcriptItemCount: 0,
                            updatedAt: Date(),
                            parentSessionID: session.parentSessionID,
                            failureReason: nil,
                            worktreeBindings: [],
                            activeWorktreeMerges: []
                        ),
                        delivery: .startedRun
                    )
                }
            )
            service.resolveOracleReviewLaunchSource = { _, targetWindow in
                let workspace = try XCTUnwrap(targetWindow.workspaceManager.activeWorkspace)
                let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
                let selectionRevision = targetWindow.workspaceManager.selectionRevisionForMCP(
                    workspaceID: workspace.id,
                    tabID: sourceTabID
                )
                let snapshot = AgentRunOracleReviewLaunchSnapshot(
                    route: .explicitWindowActiveCompose,
                    windowID: targetWindow.windowID,
                    workspaceID: workspace.id,
                    tabID: sourceTabID,
                    selectionRevision: selectionRevision,
                    promptText: "",
                    selection: StoredSelection(),
                    sourceAgentSessionID: nil,
                    routedRunID: nil
                )
                return ResolvedAgentRunOracleReviewLaunchSource(
                    snapshot: snapshot,
                    source: .unavailable(.init(
                        delegationID: UUID(),
                        sourceTabID: sourceTabID,
                        workspaceID: workspace.id,
                        sourceAgentSessionID: nil,
                        sourceAgentRunID: nil,
                        reason: .sourceCaptureFailed("Synthetic durable admission fixture")
                    ))
                )
            }
            return service
        }

        private func assertExactAdmissionState(
            in tabs: [ComposeTabState],
            initialTabs: [ComposeTabState],
            acceptedPairs: [AdmissionIdentityPair],
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let expectedTabIDs = Set(initialTabs.map(\.id))
                .union(acceptedPairs.map(\.tabID))
            XCTAssertEqual(tabs.count, expectedTabIDs.count, file: file, line: line)
            XCTAssertEqual(Set(tabs.map(\.id)), expectedTabIDs, file: file, line: line)

            let initialPairs = initialTabs.compactMap { tab in
                tab.activeAgentSessionID.map {
                    AdmissionIdentityPair(tabID: tab.id, sessionID: $0)
                }
            }
            let expectedPairs = Set(initialPairs + acceptedPairs)
            let actualPairs = tabs.compactMap { tab in
                tab.activeAgentSessionID.map {
                    AdmissionIdentityPair(tabID: tab.id, sessionID: $0)
                }
            }
            XCTAssertEqual(actualPairs.count, expectedPairs.count, file: file, line: line)
            XCTAssertEqual(Set(actualPairs), expectedPairs, file: file, line: line)
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(10),
            condition: () async -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while await !condition() {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut(description)
                }
                await Task.yield()
            }
        }

        private func makePersistentWorkspaceFixture(
            root: URL
        ) -> (manager: WorkspaceManagerViewModel, workspace: WorkspaceModel) {
            let fixture = makeManagerFixture(
                coordinator: WorkspaceAgentAdmissionCoordinator()
            )
            let tab = ComposeTabState(name: "Admission")
            let workspace = WorkspaceModel(
                name: "Admission",
                repoPaths: [],
                customStoragePath: root,
                composeTabs: [tab],
                activeComposeTabID: tab.id
            )
            fixture.manager.workspaces = [workspace]
            fixture.manager.activeWorkspace = workspace
            fixture.prompt.loadComposeTabsFromWorkspace(workspace)
            return (fixture.manager, workspace)
        }

        private func makeManagerFixture(
            coordinator: WorkspaceAgentAdmissionCoordinator,
            domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient? = nil
        ) -> (
            manager: WorkspaceManagerViewModel,
            prompt: PromptViewModel
        ) {
            let fileManager = WorkspaceFilesViewModel()
            let keyManager = KeyManager(
                secureService: SecureKeysService(
                    secureStorage: TestSecureStorageBackend()
                )
            )
            let apiSettings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: fileManager,
                apiSettingsViewModel: apiSettings,
                windowID: -882,
                settingsManager: WindowSettingsManager(windowID: -882)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: fileManager,
                promptViewModel: prompt,
                domainWorkspaceAuthorityClient: domainWorkspaceAuthorityClient,
                workspaceAgentAdmissionCoordinator: coordinator,
                performInitialWorkspaceActivation: false
            )
            return (manager, prompt)
        }

        private func makeTemporaryDirectory(named name: String) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-\(name)-\(UUID().uuidString)"
            )
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true
            )
            return url
        }

        private func makeRestoreEntry(workspaceID: UUID, workspaceName: String? = nil) -> WindowSessionEntry {
            WindowSessionEntry(
                windowKind: .standard,
                workspaceID: workspaceID,
                workspaceName: workspaceName,
                isSystemWorkspace: false,
                isEphemeral: false,
                primaryRepoPath: nil,
                lastFocused: true,
                workspaceInstanceNumber: nil
            )
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(5),
            condition: () -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while !condition() {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut(description)
                }
                await Task.yield()
            }
        }
    }

    @MainActor
    private struct DurableAdmissionWindow {
        let window: WindowState
        let runtime: MCPDomainRuntime
        let authorityRoot: URL
        let workspaceID: UUID
        let workspaceFileURL: URL
    }

    @MainActor
    private final class DistinctDurableAdmissionFixture {
        let first: DurableAdmissionWindow
        let second: DurableAdmissionWindow
        private let storageOverride: AdmissionWorkspaceStorageOverride
        private var isClosed = false
        private var isCleanedUp = false

        private init(
            first: DurableAdmissionWindow,
            second: DurableAdmissionWindow,
            storageOverride: AdmissionWorkspaceStorageOverride
        ) {
            self.first = first
            self.second = second
            self.storageOverride = storageOverride
        }

        static func make() async throws -> DistinctDurableAdmissionFixture {
            let container = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-Distinct-\(UUID().uuidString)",
                isDirectory: true
            )
            let authorityRoot = container.appendingPathComponent("state", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
            } catch {
                try? FileManager.default.removeItem(at: container)
                throw error
            }
            let storageOverride = AdmissionWorkspaceStorageOverride(authorityRoot: authorityRoot)
            let firstAuthorityRoot = authorityRoot.appendingPathComponent("authority-A", isDirectory: true)
            let secondAuthorityRoot = authorityRoot.appendingPathComponent("authority-B", isDirectory: true)
            let firstRuntime = makeRuntime(authorityRoot: firstAuthorityRoot, label: "A")
            let secondRuntime = makeRuntime(authorityRoot: secondAuthorityRoot, label: "B")
            do {
                try await firstRuntime.start()
                try await secondRuntime.start()
            } catch {
                _ = await secondRuntime.shutdown()
                _ = await firstRuntime.shutdown()
                storageOverride.restore()
                throw error
            }
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let firstWindow = WindowState(domainRuntime: firstRuntime)
            let secondWindow = WindowState(domainRuntime: secondRuntime)
            WindowStatesManager.shared.registerWindowState(firstWindow)
            WindowStatesManager.shared.registerWindowState(secondWindow)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)

            do {
                await firstWindow.workspaceManager.awaitInitialized()
                await secondWindow.workspaceManager.awaitInitialized()
                let first = try await makeDurableWindow(
                    firstWindow,
                    runtime: firstRuntime,
                    authorityRoot: firstAuthorityRoot,
                    label: "A"
                )
                let second = try await makeDurableWindow(
                    secondWindow,
                    runtime: secondRuntime,
                    authorityRoot: secondAuthorityRoot,
                    label: "B"
                )
                return DistinctDurableAdmissionFixture(
                    first: first,
                    second: second,
                    storageOverride: storageOverride
                )
            } catch {
                await close(firstWindow)
                await close(secondWindow)
                _ = await secondRuntime.shutdown()
                _ = await firstRuntime.shutdown()
                storageOverride.restore()
                throw error
            }
        }

        func withFreshRuntime<T>(
            for context: DurableAdmissionWindow,
            generation: UInt64,
            operation: (MCPDomainRuntime) async throws -> T
        ) async throws -> T {
            let restarted = MCPDomainRuntime(
                configuration: .init(
                    mode: .app,
                    profileIdentifier: "distinct-workspace-admission",
                    storageDirectory: context.authorityRoot,
                    eventDirectory: context.authorityRoot.appendingPathComponent("events-restart", isDirectory: true),
                    temporaryDirectory: context.authorityRoot.appendingPathComponent("tmp-restart", isDirectory: true),
                    externalReloadInterval: nil
                ),
                runtimeID: UUID(),
                lifecycleGeneration: generation
            )
            do {
                try await restarted.start()
                let result = try await operation(restarted)
                _ = await restarted.shutdown()
                return result
            } catch {
                _ = await restarted.shutdown()
                throw error
            }
        }

        func closeWindowsAndRuntime() async {
            guard !isClosed else { return }
            isClosed = true
            await Self.close(second.window)
            await Self.close(first.window)
            _ = await second.runtime.shutdown()
            _ = await first.runtime.shutdown()
        }

        func cleanup() async {
            guard !isCleanedUp else { return }
            isCleanedUp = true
            await closeWindowsAndRuntime()
            storageOverride.restore()
        }

        private static func makeRuntime(authorityRoot: URL, label: String) -> MCPDomainRuntime {
            MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "distinct-workspace-admission",
                storageDirectory: authorityRoot,
                eventDirectory: authorityRoot.appendingPathComponent("events-\(label)", isDirectory: true),
                temporaryDirectory: authorityRoot.appendingPathComponent("tmp-\(label)", isDirectory: true),
                externalReloadInterval: nil
            ))
        }

        private static func makeDurableWindow(
            _ window: WindowState,
            runtime: MCPDomainRuntime,
            authorityRoot: URL,
            label: String
        ) async throws -> DurableAdmissionWindow {
            let originalTab = ComposeTabState(name: "Distinct durable foreground \(label)")
            let workspace = WorkspaceModel(
                name: "Distinct durable admission \(label) \(UUID().uuidString.prefix(8))",
                repoPaths: [],
                composeTabs: [originalTab],
                activeComposeTabID: originalTab.id
            )
            let workspaceFileURL = window.workspaceManager.workspaceFileURL(for: workspace)
            try await createCommittedWorkspace(
                workspace,
                authority: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: window.windowID
                ),
                fileURL: workspaceFileURL
            )
            // A sibling window can publish a catalog projection while this synthetic workspace is
            // being created, so establish the local projection from the workspace just committed.
            if !window.workspaceManager.workspaces.contains(where: { $0.id == workspace.id }) {
                window.workspaceManager.workspaces.append(workspace)
            }
            let storedWorkspace = try XCTUnwrap(
                window.workspaceManager.workspaces.first { $0.id == workspace.id }
            )
            try await activateDurableWorkspace(
                storedWorkspace,
                in: window,
                reason: "distinctWorkspaceAdmissionAcceptance"
            )
            _ = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            return DurableAdmissionWindow(
                window: window,
                runtime: runtime,
                authorityRoot: authorityRoot,
                workspaceID: workspace.id,
                workspaceFileURL: workspaceFileURL
            )
        }

        private static func close(_ window: WindowState) async {
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
        }
    }

    @MainActor
    private final class DurableAgentAdmissionFixture {
        let authorityRoot: URL
        let storageOverride: AdmissionWorkspaceStorageOverride
        let runtime: MCPDomainRuntime
        let window: WindowState
        let workspaceID: UUID
        let workspaceFileURL: URL
        private var peerWindows: [WindowState] = []
        private var isClosed = false
        private var isCleanedUp = false

        private init(
            authorityRoot: URL,
            storageOverride: AdmissionWorkspaceStorageOverride,
            runtime: MCPDomainRuntime,
            window: WindowState,
            workspaceID: UUID,
            workspaceFileURL: URL
        ) {
            self.authorityRoot = authorityRoot
            self.storageOverride = storageOverride
            self.runtime = runtime
            self.window = window
            self.workspaceID = workspaceID
            self.workspaceFileURL = workspaceFileURL
        }

        static func make(
            repoPaths: [String] = [],
            tabs: [ComposeTabState] = [ComposeTabState(name: "Durable foreground")]
        ) async throws -> DurableAgentAdmissionFixture {
            let container = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-Durable-\(UUID().uuidString)",
                isDirectory: true
            )
            let (authorityRoot, storageOverride, runtime) = try makeIsolatedRuntime(
                container: container,
                profileIdentifier: "same-workspace-admission"
            )
            do {
                try await runtime.start()
            } catch {
                storageOverride.restore()
                throw error
            }

            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState(domainRuntime: runtime)
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            do {
                await window.workspaceManager.awaitInitialized()
                let workspace = WorkspaceModel(
                    name: "Concurrent durable admission \(UUID().uuidString.prefix(8))",
                    repoPaths: repoPaths,
                    composeTabs: tabs,
                    activeComposeTabID: tabs.first?.id
                )
                let workspaceFileURL = window.workspaceManager.workspaceFileURL(for: workspace)
                try await createCommittedWorkspace(
                    workspace,
                    authority: DomainWorkspaceAuthorityClient(
                        store: runtime.workspaceStore,
                        windowID: window.windowID
                    ),
                    fileURL: workspaceFileURL
                )
                // Catalog projection and fixture creation are independent publications; the test
                // window must expose the workspace that the authority has already committed.
                if !window.workspaceManager.workspaces.contains(where: { $0.id == workspace.id }) {
                    window.workspaceManager.workspaces.append(workspace)
                }
                let storedWorkspace = try XCTUnwrap(
                    window.workspaceManager.workspaces.first { $0.id == workspace.id }
                )
                try await activateDurableWorkspace(
                    storedWorkspace,
                    in: window,
                    reason: "sameWorkspaceAdmissionAcceptance"
                )
                let canonicalSnapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
                let canonical = try XCTUnwrap(canonicalSnapshot)
                guard canonical.health == .writable else {
                    throw AdmissionTestError.fixtureSetup("canonical workspace was not writable")
                }
                return DurableAgentAdmissionFixture(
                    authorityRoot: authorityRoot,
                    storageOverride: storageOverride,
                    runtime: runtime,
                    window: window,
                    workspaceID: workspace.id,
                    workspaceFileURL: workspaceFileURL
                )
            } catch {
                window.beginClose()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
                _ = await runtime.shutdown()
                storageOverride.restore()
                throw error
            }
        }

        func makeFreshRuntime(generation: UInt64) -> MCPDomainRuntime {
            MCPDomainRuntime(
                configuration: .init(
                    mode: .app,
                    profileIdentifier: "same-workspace-admission",
                    storageDirectory: authorityRoot,
                    eventDirectory: authorityRoot.appendingPathComponent("events-restart", isDirectory: true),
                    temporaryDirectory: authorityRoot.appendingPathComponent("tmp-restart", isDirectory: true),
                    externalReloadInterval: nil
                ),
                runtimeID: UUID(),
                lifecycleGeneration: generation
            )
        }

        func makePeerWindow() async throws -> WindowState {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let peer = WindowState(domainRuntime: runtime)
            WindowStatesManager.shared.registerWindowState(peer)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            peerWindows.append(peer)
            await peer.workspaceManager.awaitInitialized()

            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while peer.workspaceManager.workspace(withID: workspaceID) == nil {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut("peer window workspace projection")
                }
                await Task.yield()
            }
            let workspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: workspaceID))
            try await activateDurableWorkspace(
                workspace,
                in: peer,
                reason: "sameWorkspacePeerAdmissionAcceptance"
            )
            return peer
        }

        func withFreshRuntime<T>(
            generation: UInt64,
            operation: (MCPDomainRuntime) async throws -> T
        ) async throws -> T {
            let restarted = makeFreshRuntime(generation: generation)
            do {
                try await restarted.start()
                let result = try await operation(restarted)
                _ = await restarted.shutdown()
                return result
            } catch {
                _ = await restarted.shutdown()
                throw error
            }
        }

        func closeWindowAndRuntime() async {
            guard !isClosed else { return }
            isClosed = true
            for peer in peerWindows.reversed() {
                peer.beginClose()
                await peer.tearDown()
                WindowStatesManager.shared.unregisterWindowState(peer)
            }
            peerWindows.removeAll()
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            _ = await runtime.shutdown()
        }

        func cleanup() async {
            guard !isCleanedUp else { return }
            isCleanedUp = true
            await closeWindowAndRuntime()
            storageOverride.restore()
        }
    }

    /// Builds a runtime whose storage directory is `container/state`, without starting it, and points
    /// workspace storage at `container/state/Workspaces`. Callers start the runtime themselves because
    /// each registers its cleanup at a different point. Keep the returned override alive until cleanup:
    /// its deinit restores the storage setting and deletes `container`.
    @MainActor
    private func makeIsolatedRuntime(
        container: URL,
        profileIdentifier: String
    ) throws -> (
        authorityRoot: URL,
        storageOverride: AdmissionWorkspaceStorageOverride,
        runtime: MCPDomainRuntime
    ) {
        let authorityRoot = container.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
        let storageOverride = AdmissionWorkspaceStorageOverride(authorityRoot: authorityRoot)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: profileIdentifier,
            storageDirectory: authorityRoot,
            eventDirectory: authorityRoot.appendingPathComponent("events", isDirectory: true),
            temporaryDirectory: authorityRoot.appendingPathComponent("tmp", isDirectory: true),
            externalReloadInterval: nil
        ))
        return (authorityRoot, storageOverride, runtime)
    }

    @MainActor
    private func createCommittedWorkspace(
        _ workspace: WorkspaceModel,
        authority: DomainWorkspaceAuthorityClient,
        fileURL: URL
    ) async throws {
        let creation = try await authority.create(workspace, fileURL: fileURL)
        guard creation.disposition == .applied else {
            throw AdmissionTestError.fixtureSetup("explicit workspace creation did not commit")
        }
        await WorkspaceManagerViewModel.WorkspaceDiskWriter.shared.flush(url: fileURL)
    }

    @MainActor
    private func activateDurableWorkspace(
        _ workspace: WorkspaceModel,
        in window: WindowState,
        reason: String
    ) async throws {
        let manager = window.workspaceManager
        if manager.activeWorkspaceID == workspace.id {
            // Initial authority projection can select the fixture target before setup requests it.
            // Reset through the system workspace so every test exercises the complete switch path.
            let systemWorkspace = try XCTUnwrap(
                manager.workspaces.first { $0.isSystemWorkspace && $0.id != workspace.id }
            )
            let resetResult = await manager.switchWorkspace(
                to: systemWorkspace,
                saveState: false,
                reason: "\(reason).reset"
            )
            guard resetResult.didSwitch else {
                throw AdmissionTestError.fixtureSetup(
                    resetResult.message ?? "system workspace reset did not complete"
                )
            }
        }

        let switchResult = await manager.switchWorkspace(
            to: workspace,
            saveState: false,
            reason: reason
        )
        guard switchResult.didSwitch else {
            throw AdmissionTestError.fixtureSetup(
                switchResult.message ?? "durable workspace did not become active"
            )
        }
        let activeWorkspace = try XCTUnwrap(manager.activeWorkspace)
        guard activeWorkspace.id == workspace.id else {
            throw AdmissionTestError.fixtureSetup("durable workspace activation selected the wrong target")
        }
        window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace)
        // Finish the scheduled chat writes before tests record their workspace baseline.
        await window.oracleViewModel.loadSessionsFromWorkspace()
    }

    private final class AdmissionWorkspaceStorageOverride {
        private let defaults: UserDefaults
        private let priorStoragePath: String?
        private let cleanupRoot: URL
        private var isRestored = false

        init(authorityRoot: URL, defaults: UserDefaults = .standard) {
            self.defaults = defaults
            priorStoragePath = defaults.string(forKey: "GlobalCustomStorageURL")
            cleanupRoot = authorityRoot.deletingLastPathComponent()
            defaults.set(
                authorityRoot.appendingPathComponent("Workspaces", isDirectory: true).path,
                forKey: "GlobalCustomStorageURL"
            )
        }

        func restore() {
            guard !isRestored else { return }
            isRestored = true
            if let priorStoragePath {
                defaults.set(priorStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                defaults.removeObject(forKey: "GlobalCustomStorageURL")
            }
            try? FileManager.default.removeItem(at: cleanupRoot)
        }

        deinit {
            restore()
        }
    }

    private struct AdmissionIdentityPair: Hashable {
        let tabID: UUID
        let sessionID: UUID
    }

    private extension [ComposeTabState] {
        func containsIdentity(_ pair: AdmissionIdentityPair) -> Bool {
            contains { tab in
                tab.id == pair.tabID && tab.activeAgentSessionID == pair.sessionID
            }
        }
    }

    private final class AdmissionLifecycleEventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [AgentSessionLifecycleAuthority.Event] = []

        func record(_ event: AgentSessionLifecycleAuthority.Event) {
            lock.withLock { events.append(event) }
        }

        func snapshot() -> [AgentSessionLifecycleAuthority.Event] {
            lock.withLock { events }
        }
    }

    private final class ProvisionalAdmissionIdentityRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var captured: AdmissionIdentityPair?

        func record(_ pair: AdmissionIdentityPair) {
            lock.withLock {
                if captured == nil {
                    captured = pair
                }
            }
        }

        func value() -> AdmissionIdentityPair? {
            lock.withLock { captured }
        }
    }

    private actor AdmissionProviderRecorder {
        struct Observation {
            let tabID: UUID
            let sessionID: UUID
            let lifecycleIdentity: AgentSessionLifecycleAuthority.Identity?
        }

        private let expectedCount: Int
        private let blockProviders: Bool
        private var values: [Observation] = []
        private var counts: [AdmissionIdentityPair: Int] = [:]
        private var isReleased = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        init(expectedCount: Int, blockProviders: Bool = true) {
            self.expectedCount = expectedCount
            self.blockProviders = blockProviders
        }

        func recordAndWait(_ observation: Observation) async throws {
            let pair = AdmissionIdentityPair(tabID: observation.tabID, sessionID: observation.sessionID)
            counts[pair, default: 0] += 1
            guard counts[pair] == 1 else {
                throw AdmissionTestError.duplicateProviderDispatch(pair)
            }
            guard values.count < expectedCount else {
                throw AdmissionTestError.excessProviderDispatch(expectedCount)
            }
            values.append(observation)
            guard blockProviders, !isReleased else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func count() -> Int {
            values.count
        }

        func observations() -> [Observation] {
            values
        }

        func attemptCounts() -> [AdmissionIdentityPair: Int] {
            counts
        }

        func releaseAll() {
            isReleased = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    @MainActor
    private final class AdmissionSaveAttempts {
        var retriesLeft: [Int] = []
    }

    private actor AdmissionSaveGate {
        private var didEnter = false
        private var isOpen = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterFirstAndWait() async {
            guard !didEnter else { return }
            didEnter = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            waiters.forEach { $0.resume() }
            guard !isOpen else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func hasEntered() -> Bool {
            didEnter
        }

        func open() {
            isOpen = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private enum AdmissionTestError: Error {
        case expected
        case queuePhaseSentinel(UUID)
        case timedOut(String)
        case fixtureSetup(String)
        case duplicateProviderDispatch(AdmissionIdentityPair)
        case excessProviderDispatch(Int)
    }

    private actor AdmissionStartTaskTerminationProbe {
        private var count = 0

        func recordTermination() {
            count += 1
        }

        func terminationCount() -> Int {
            count
        }
    }

    private actor AdmissionOrderRecorder {
        private var recorded: [UUID] = []

        func append(_ id: UUID) {
            recorded.append(id)
        }

        func values() -> [UUID] {
            recorded
        }
    }

    private actor AdmissionHandoffGate {
        private var entered = false
        private var isOpen = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            entered = true
            let pendingEntryWaiters = entryWaiters
            entryWaiters.removeAll()
            pendingEntryWaiters.forEach { $0.resume() }
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }

        func waitUntilEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let pendingReleaseWaiters = releaseWaiters
            releaseWaiters.removeAll()
            pendingReleaseWaiters.forEach { $0.resume() }
        }
    }

    private actor AdmissionTestSuiteGate {
        static let shared = AdmissionTestSuiteGate()

        private var isHeld = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            guard isHeld else {
                isHeld = true
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            guard !waiters.isEmpty else {
                isHeld = false
                return
            }
            waiters.removeFirst().resume()
        }
    }
#endif
