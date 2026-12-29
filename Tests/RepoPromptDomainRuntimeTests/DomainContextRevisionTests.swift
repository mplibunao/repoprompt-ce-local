import Foundation
import os
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainContextRevisionTests: XCTestCase {
    func testWorkingEditToOneTabAdvancesOnlyThatTabsContextRevision() async throws {
        let stage = try await Stage(self, texts: ["", ""])
        let runtime = try await stage.startRuntime()
        let (edited, untouched) = (stage.tab(0), stage.tab(1))
        let editedBeforeSnapshot = await runtime.contextStore.snapshot(edited)
        let untouchedBeforeSnapshot = await runtime.contextStore.snapshot(untouched)
        let editedBefore = try XCTUnwrap(editedBeforeSnapshot).revisions
        let untouchedBefore = try XCTUnwrap(untouchedBeforeSnapshot).revisions

        // Direct-headless prompt and selection writes send the tab's expected revision, which the
        // authority admits only when the edit changes exactly one tab.
        let outcome = try await stage.execute(
            .replaceWorkingDocument(stage.document(["changed", ""])),
            on: runtime,
            from: 1,
            tabRevision: editedBefore.workingRevision
        )

        XCTAssertEqual(outcome.disposition, .applied, outcome.diagnostic ?? "")
        let editedAfterSnapshot = await runtime.contextStore.snapshot(edited)
        let untouchedAfterSnapshot = await runtime.contextStore.snapshot(untouched)
        let nextWorking = editedBefore.workingRevision + 1
        XCTAssertEqual(
            try XCTUnwrap(editedAfterSnapshot).revisions,
            DomainRevisionState(
                workingRevision: nextWorking,
                savedRevision: editedBefore.savedRevision,
                dirtyRevision: nextWorking
            )
        )
        XCTAssertEqual(try XCTUnwrap(untouchedAfterSnapshot).revisions, untouchedBefore)
    }

    #if DEBUG
        // MARK: - Several writers

        /// A commit lands while a save waits for the disk.
        func testASaveDoesNotWriteAnOlderDocumentAgain() async throws {
            let stage = try await Stage(self)
            let runtime = try await stage.startRuntime()
            try await stage.commit(["one"], on: runtime, from: 1)
            let gate = Gate()
            await runtime.workspaceStore.testSetBeforeSavedPersistence { _ in await gate.enter() }
            let save = Task { await stage.save(on: runtime, from: 2) }
            try await gate.waitUntilEntered()
            try await stage.commit(["two"], on: runtime, from: 2)
            await gate.open()
            let outcome = await save.value

            XCTAssertEqual(outcome.errorCode, .stateConflict, outcome.diagnostic ?? "")
            XCTAssertEqual(outcome.workspace?.document.texts, ["two"])
            let journal = try await stage.journal()
            XCTAssertEqual(journal.texts, ["two"])
            XCTAssertEqual(journal.revisions.workingRevision, 3)
        }

        func testOnlyOneOfTwoCommitsFromTheSameRevisionIsTaken() async throws {
            let stage = try await Stage(self)
            let runtime = try await stage.startRuntime()
            let gates = [Gate(), Gate()]
            await runtime.workspaceStore.testSetBeforeWorkingPersistence { _ in
                let isFirst = await !gates[0].isEntered
                await gates[isFirst ? 0 : 1].enter()
            }
            let first = Task { try await stage.execute(.replaceWorkingDocument(stage.document(["one"])), on: runtime, from: 1) }
            try await gates[0].waitUntilEntered()
            let second = Task { try await stage.execute(.replaceWorkingDocument(stage.document(["two"])), on: runtime, from: 1) }
            try await gates[1].waitUntilEntered()
            await gates[0].open()
            let taken = try await first.value
            await gates[1].open()
            let refused = try await second.value

            XCTAssertEqual(taken.disposition, .applied, taken.diagnostic ?? "")
            XCTAssertEqual(refused.errorCode, .stateConflict, refused.diagnostic ?? "")
            let journal = try await stage.journal()
            XCTAssertEqual(journal.texts, ["one"])
        }

        /// Another process has written the journal and the file since. Nothing newer may be written over it, whether or
        /// not this runtime has an edit that isn't in the file yet.
        func testAPeriodicCheckTakesTheNewerJournal() async throws {
            for hasUnsavedEdit in [true, false] {
                let stage = try await Stage(self)
                let checking = try await stage.startRuntime()
                if hasUnsavedEdit {
                    try await stage.commit(["mine"], on: checking, from: 1)
                }
                let other = try await stage.startRuntime()
                let revision: UInt64 = hasUnsavedEdit ? 2 : 1
                try await stage.commit(["mine", "a new tab"], on: other, from: revision)
                _ = await stage.save(on: other, from: revision + 1)
                let written = try await stage.journal()
                let eventsBefore = await checking.workspaceStore.snapshot().publicationSequence
                let activity = await checking.workspaceStore.reloadExternalChanges()

                XCTAssertEqual(activity, .changed, "unsaved edit: \(hasUnsavedEdit)")
                let known = try await stage.newest(on: checking)
                XCTAssertEqual(known.texts, ["mine", "a new tab"], "unsaved edit: \(hasUnsavedEdit)")
                XCTAssertEqual(known.revisions, written.revisions, "unsaved edit: \(hasUnsavedEdit)")
                let journal = try await stage.journal()
                XCTAssertEqual(journal.revisions, written.revisions, "unsaved edit: \(hasUnsavedEdit)")
                XCTAssertEqual(journal.texts, ["mine", "a new tab"], "unsaved edit: \(hasUnsavedEdit)")
                let eventsAfter = await checking.workspaceStore.snapshot().publicationSequence
                XCTAssertGreaterThan(eventsAfter, eventsBefore, "unsaved edit: \(hasUnsavedEdit)")
            }
        }

        /// Only the saved revision has changed, and this runtime has to know that its edit is in the file now.
        func testAPeriodicCheckLearnsThatTheSameRevisionWasSaved() async throws {
            let stage = try await Stage(self)
            let checking = try await stage.startRuntime()
            try await stage.commit(["mine"], on: checking, from: 1)
            let other = try await stage.startRuntime()
            _ = await stage.save(on: other, from: 2)
            let activity = await checking.workspaceStore.reloadExternalChanges()

            XCTAssertEqual(activity, .changed)
            let saved = DomainRevisionState(workingRevision: 2, savedRevision: 2, dirtyRevision: nil)
            let known = try await stage.newest(on: checking)
            XCTAssertEqual(known.revisions, saved)
            let journal = try await stage.journal()
            XCTAssertEqual(journal.revisions, saved)
            XCTAssertEqual(journal.texts, ["mine"])
        }

        func testASaveDuringACommitDoesNotLookLikeAnOutsideEdit() async throws {
            let stage = try await Stage(self, texts: ["old", "before"])
            let runtime = try await stage.startRuntime()
            let store = runtime.workspaceStore
            try await stage.commit(["saved", "also saved"], on: runtime, from: 1)
            await store.testSetBeforeWorkingPersistence { _ in
                let saved = await stage.save(on: runtime, from: 2)
                XCTAssertEqual(saved.disposition, .applied)
            }
            let edit = try DomainWorkspaceCommandEnvelope(
                operationID: UUID(),
                expectedWorkspaceRevision: 2,
                origin: .standalone,
                command: .replaceWorkingDocument(stage.document(["saved", "later"]))
            )
            let applied = await store.execute(edit)
            await store.testSetBeforeWorkingPersistence(nil)
            XCTAssertEqual(applied.disposition, .applied, applied.diagnostic ?? "")

            let journal = stage.runtimeRoot.appendingPathComponent("working-journals/\(stage.workspaceID.uuidString).json")
            let before = try Data(contentsOf: journal)
            let snapshot = await store.snapshot()
            let workspace = try XCTUnwrap(snapshot.workspaces.first)
            XCTAssertEqual(workspace.revisions.savedRevision, 2)
            XCTAssertEqual(workspace.contexts.map(\.revisions.savedRevision), [2, 2])
            XCTAssertEqual(workspace.contexts.map(\.revisions.dirtyRevision), [nil, 3])

            let activity = await store.reloadExternalChanges()
            let after = await store.snapshot()
            XCTAssertEqual(activity, .unchanged, "Polling mistook our save for an outside edit")
            XCTAssertEqual(after.publicationSequence, snapshot.publicationSequence)
            XCTAssertEqual(try Data(contentsOf: journal), before, "Polling rewrote the journal")

            let reopened = try await stage.startRuntime()
            let replay = await reopened.workspaceStore.execute(edit)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.before, DomainRevisionState(workingRevision: 2, savedRevision: 2, dirtyRevision: nil))
            XCTAssertEqual(replay.before, applied.before)
            XCTAssertEqual(applied.after, workspace.revisions)
            XCTAssertEqual(replay.after, applied.after, "A retry must report the edit with the saved revision")
        }

        /// A writer that names a later revision than the runtime knows has seen a newer document.
        func testARuntimeReadsTheJournalBeforeItRefusesANewerRevision() async throws {
            let stage = try await Stage(self)
            let behind = try await stage.startRuntime()
            let other = try await stage.startRuntime()
            try await stage.commit(["theirs"], on: other, from: 1)
            try await stage.commit(["theirs", "mine"], on: behind, from: 2)

            try await stage.commit(["theirs again", "mine"], on: other, from: 3)
            let saved = await stage.save(on: behind, from: 4)
            XCTAssertEqual(saved.disposition, .applied, saved.diagnostic ?? "")
            XCTAssertEqual(try stage.savedTexts(), ["theirs again", "mine"])
        }

        /// The answer to a save without changes comes back after a later commit has ended.
        func testALateAnswerDoesNotReplaceANewerRecord() async throws {
            let stage = try await Stage(self)
            let runtime = try await stage.startRuntime()
            let gate = Gate()
            await runtime.workspaceStore.testSetAfterUnchangedPersistence { _ in await gate.enter() }
            let save = Task { await stage.save(on: runtime, from: 1) }
            try await gate.waitUntilEntered()
            try await stage.commit(["newer"], on: runtime, from: 1)
            await gate.open()
            _ = await save.value

            let known = try await stage.newest(on: runtime)
            XCTAssertEqual(known.texts, ["newer"])
            XCTAssertEqual(known.revisions.workingRevision, 2)
        }

        func testALateAnswerDoesNotBringBackADeletedWorkspace() async throws {
            let stage = try await Stage(self)
            let runtime = try await stage.startRuntime()
            let gate = Gate()
            await runtime.workspaceStore.testSetAfterUnchangedPersistence { _ in await gate.enter() }
            let save = Task { await stage.save(on: runtime, from: 1) }
            try await gate.waitUntilEntered()
            let deletion = await stage.execute(.deleteWorkspace(workspaceID: stage.workspaceID), on: runtime, from: 1)
            XCTAssertEqual(deletion.disposition, .applied, deletion.diagnostic ?? "")
            await gate.open()
            _ = await save.value

            let found = await runtime.workspaceStore.canonicalWorkspaceSnapshot(stage.workspaceID)
            XCTAssertNil(found)
        }

        func testAnEditAfterStartupKeepsTheOtherTabsSave() async throws {
            let stage = try await Stage(self, texts: ["old", "second"])
            let writer = try await stage.startRuntime()
            try await stage.commit(["saved", "second"], on: writer, from: 1)

            // With no lock yet, the writer can finish its save between the server's two reads.
            try FileManager.default.removeItem(at: stage.lockURL)
            let firstRead = OSAllocatedUnfairLock(initialState: true)
            let readFile = expectation(description: "The server read the workspace file")
            let readJournal = DispatchSemaphore(value: 0)
            let server = stage.reader {
                let shouldPause = firstRead.withLock { first in
                    defer { first = false }
                    return first
                }
                guard shouldPause else { return }
                readFile.fulfill()
                XCTAssertEqual(readJournal.wait(timeout: .now() + 5), .success)
            }
            async let startup = server.snapshot()
            await fulfillment(of: [readFile], timeout: 5)
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.lockURL.path))
            let saved = await stage.save(on: writer, from: 2)
            readJournal.signal()
            XCTAssertEqual(saved.disposition, .applied)

            let catalog = await startup
            let workspace = try XCTUnwrap(catalog.workspaces.first)
            let first = try XCTUnwrap(workspace.document.texts.first)
            let edit = try await server.execute(.init(
                operationID: UUID(),
                expectedWorkspaceRevision: workspace.revisions.workingRevision,
                expectedContextRevision: workspace.contexts[1].revisions.workingRevision,
                origin: .standalone,
                command: .replaceWorkingDocument(stage.document([first, "edited"]))
            ))
            XCTAssertEqual(edit.disposition, .applied, edit.diagnostic ?? "")
            let reopened = try await stage.journal()
            XCTAssertEqual(reopened.texts, ["saved", "edited"], "The server undid the save in the first tab")
        }

        func testAWorkspaceThatKeepsChangingAtStartupRecoversOnRefresh() async throws {
            let stage = try await Stage(self)
            let lock = open(stage.lockURL.path, O_RDWR)
            XCTAssertGreaterThanOrEqual(lock, 0)
            defer { close(lock) }
            XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)

            let changes = try (1 ... 4).map { try stage.document(["change \($0)"]).documentBytes }
            let remaining = OSAllocatedUnfairLock(initialState: changes[...])
            let server = stage.reader {
                guard let bytes = remaining.withLock({ $0.popFirst() }) else { return }
                do {
                    try bytes.write(to: stage.fileURL, options: .atomic)
                } catch {
                    XCTFail("Could not replace the file: \(error)")
                }
            }
            let ready = expectation(description: "The server starts while the writer holds the lock")
            let startup = Task {
                let snapshot = await server.snapshot()
                ready.fulfill()
                return snapshot
            }
            await fulfillment(of: [ready], timeout: 1)
            XCTAssertEqual(flock(lock, LOCK_UN), 0)
            let initial = await startup.value
            let workspace = try XCTUnwrap(initial.workspaces.first)
            XCTAssertFalse(workspace.health.acceptsMutations, "The server allowed edits to a changing workspace")
            XCTAssertTrue(remaining.withLock { $0.isEmpty }, "Startup gave up before the third reread")

            await server.reloadExternalChanges()
            let refreshed = await server.canonicalWorkspaceSnapshot(stage.workspaceID)
            XCTAssertEqual(refreshed?.health, .writable)
            XCTAssertEqual(refreshed?.document.texts, ["change 4"])
        }

        /// A save writes the file and then the journal. The reader holds the workspace lock across both reads.
        func testARefreshDoesNotCombineAnOldFileWithANewJournal() async throws {
            let stage = try await Stage(self)
            _ = try await stage.startRuntime()
            let couldSave = OSAllocatedUnfairLock(initialState: Bool?.none)
            var persistence = stage.persistence
            persistence.testBeforeReadingTheJournal = {
                let isFree = stage.workspaceLockIsFree()
                couldSave.withLock { $0 = isFree }
            }
            _ = await persistence.bootstrap()
            XCTAssertEqual(couldSave.withLock { $0 }, false, "A save could run between startup reads")
            couldSave.withLock { $0 = nil }
            let refreshed = await persistence.refreshWorkspace(workspaceID: stage.workspaceID, fallbackFileURL: stage.fileURL)
            XCTAssertEqual(refreshed?.workspace?.document.texts, ["First"])
            XCTAssertEqual(couldSave.withLock { $0 }, false)
        }

        func testAStaleRuntimeLearnsFromAnUnchangedSave() async throws {
            let stage = try await Stage(self)
            let stale = try await stage.startRuntime()
            let other = try await stage.startRuntime()
            try await stage.commit(["theirs"], on: other, from: 1)
            let eventsBefore = await stale.workspaceStore.snapshot().publicationSequence
            let refused = await stage.save(on: stale, from: 1)
            XCTAssertEqual(refused.errorCode, .stateConflict, refused.diagnostic ?? "")
            XCTAssertEqual(refused.workspace?.document.texts, ["theirs"])
            let eventsAfter = await stale.workspaceStore.snapshot().publicationSequence
            XCTAssertGreaterThan(eventsAfter, eventsBefore)

            let saved = await stage.save(on: stale, from: 2)
            XCTAssertEqual(saved.disposition, .applied, saved.diagnostic ?? "")
            XCTAssertEqual(try stage.savedTexts(), ["theirs"])
        }

        func testASaveSaysThatAnotherProcessDeletedTheWorkspace() async throws {
            let stage = try await Stage(self)
            let stale = try await stage.startRuntime()
            try await stage.commit(["mine"], on: stale, from: 1)
            let other = try await stage.startRuntime()
            let deletion = await stage.execute(.deleteWorkspace(workspaceID: stage.workspaceID), on: other, from: 2)
            XCTAssertEqual(deletion.disposition, .applied, deletion.diagnostic ?? "")
            let refused = await stage.save(on: stale, from: 2)
            XCTAssertEqual(refused.errorCode, .workspaceUnavailable, refused.diagnostic ?? "")
            let found = await stale.workspaceStore.canonicalWorkspaceSnapshot(stage.workspaceID)
            XCTAssertNil(found)
        }
    #endif
}

/// A storage folder with one saved workspace at revision 1. Several runtimes on it are what the app and a headless
/// process are to each other. Each tab is described by its text.
private struct Stage: @unchecked Sendable {
    let workspaceID = UUID()
    let configuration: DomainRuntimeConfiguration
    let fileURL: URL
    private let testCase: XCTestCase
    private let tabIDs = (0 ..< 3).map { _ in UUID() }

    init(_ testCase: XCTestCase, texts: [String] = ["First"]) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("domain-writers-\(UUID().uuidString)", isDirectory: true)
        self.testCase = testCase
        configuration = DomainRuntimeConfiguration(
            mode: .standalone,
            profileIdentifier: "domain-writers",
            storageDirectory: root.appendingPathComponent("state", isDirectory: true),
            eventDirectory: root.appendingPathComponent("events", isDirectory: true),
            temporaryDirectory: root.appendingPathComponent("tmp", isDirectory: true),
            externalReloadInterval: nil
        )
        fileURL = configuration.workspaceStorageDirectory
            .appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: "writers", id: workspaceID), isDirectory: true)
            .appendingPathComponent("workspace.json")
        testCase.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let created = try await execute(.createWorkspace(document(texts)), on: startRuntime(), from: 0)
        XCTAssertEqual(created.disposition, .applied, created.diagnostic ?? "")
    }

    /// Reads the disk by itself, without a runtime.
    var persistence: DomainPersistenceCoordinator {
        DomainPersistenceCoordinator(
            configuration: configuration,
            identity: DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 0, mode: .standalone, createdAt: Date())
        )
    }

    func startRuntime() async throws -> MCPDomainRuntime {
        let runtime = MCPDomainRuntime(configuration: configuration)
        try await runtime.start()
        testCase.addTeardownBlock { _ = await runtime.shutdown() }
        return runtime
    }

    func document(_ texts: [String]) throws -> DomainWorkspaceDocument {
        let tabs = zip(tabIDs, texts).map { id, text in
            ["id": id.uuidString, "name": "Tab", "prompt": text, "selectedPaths": []] as [String: Any]
        }
        let object: [String: Any] = [
            "id": workspaceID.uuidString,
            "schemaVersion": 1,
            "name": "writers",
            "repoPaths": [],
            "isSystemWorkspace": false,
            "isHiddenInMenus": false,
            "activeComposeTabID": tabIDs[0].uuidString,
            "composeTabs": tabs
        ]
        return try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            fileURL: fileURL
        )
    }

    func tab(_ index: Int) -> DomainContextIdentity {
        DomainContextIdentity(workspaceID: workspaceID, contextID: tabIDs[index])
    }

    func execute(
        _ command: DomainWorkspaceCommand,
        on runtime: MCPDomainRuntime,
        from revision: UInt64,
        tabRevision: UInt64? = nil
    ) async -> DomainCommandOutcome {
        await runtime.workspaceStore.execute(DomainWorkspaceCommandEnvelope(
            operationID: UUID(),
            expectedWorkspaceRevision: revision,
            expectedContextRevision: tabRevision,
            origin: .standalone,
            command: command
        ))
    }

    func commit(
        _ texts: [String],
        on runtime: MCPDomainRuntime,
        from revision: UInt64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let outcome = try await execute(.replaceWorkingDocument(document(texts)), on: runtime, from: revision)
        XCTAssertEqual(outcome.disposition, .applied, outcome.diagnostic ?? "", file: file, line: line)
    }

    func save(on runtime: MCPDomainRuntime, from revision: UInt64) async -> DomainCommandOutcome {
        await execute(.saveWorkspaceDocument(workspaceID: workspaceID), on: runtime, from: revision)
    }

    func newest(on runtime: MCPDomainRuntime) async throws -> (texts: [String], revisions: DomainRevisionState) {
        let answer = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
        let snapshot = try XCTUnwrap(answer)
        return (snapshot.document.texts, snapshot.revisions)
    }

    /// What a relaunch would load.
    func journal() async throws -> (texts: [String], revisions: DomainRevisionState) {
        let loaded = await persistence.bootstrap().workspaces.first { $0.document.workspaceID == workspaceID }
        let workspace = try XCTUnwrap(loaded)
        return (workspace.document.texts, workspace.revisions)
    }

    func savedTexts() throws -> [String] {
        try DomainWorkspaceDocument.decode(documentBytes: Data(contentsOf: fileURL), fileURL: fileURL).texts
    }

    #if DEBUG
        func reader(beforeReadingJournal: @escaping @Sendable () -> Void) -> DomainWorkspaceStore {
            var coordinator = persistence
            coordinator.testBeforeReadingTheJournal = beforeReadingJournal
            return DomainWorkspaceStore(authority: DomainWorkspaceContextAuthority(
                identity: DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 0, mode: .standalone, createdAt: Date()),
                persistence: coordinator,
                metrics: .disabled
            ))
        }
    #endif

    var runtimeRoot: URL {
        DomainRuntimeConfiguration.runtimeRootDirectory(
            storageDirectory: configuration.storageDirectory,
            profileIdentifier: configuration.profileIdentifier
        )
    }

    var lockURL: URL {
        runtimeRoot.appendingPathComponent("locks/workspace-\(workspaceID.uuidString).lock")
    }

    func workspaceLockIsFree() -> Bool {
        let descriptor = open(lockURL.path, O_RDWR)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }
}

private extension DomainWorkspaceDocument {
    var texts: [String] {
        let object = try? JSONSerialization.jsonObject(with: documentBytes) as? [String: Any]
        return (object?["composeTabs"] as? [[String: Any]])?.compactMap { $0["prompt"] as? String } ?? []
    }
}

/// Holds the first operation that enters it. The others pass.
actor Gate {
    private(set) var isEntered = false
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    func enter() async {
        guard !isEntered else { return }
        isEntered = true
        guard !isOpen else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }

    func waitUntilEntered() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !isEntered {
            guard ContinuousClock.now < deadline else {
                open()
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
