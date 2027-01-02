import Foundation
import RepoPromptDomainRuntime

struct DomainWorkspaceSaveOperationIDs {
    let working: UUID
    let saved: UUID

    init(working: UUID = UUID(), saved: UUID = UUID()) {
        self.working = working
        self.saved = saved
    }
}

struct DomainWorkspaceFailClosedSaveOutcome {
    let working: DomainCommandOutcome?
    let saved: DomainCommandOutcome?

    var finalOutcome: DomainCommandOutcome? {
        saved ?? working
    }

    var workingCommitted: Bool {
        working?.isSuccessfulDomainMutation == true
    }
}

/// Revisioned app-process client for the runtime-owned workspace/context authority.
/// It is the only production persistence dependency injected into a workspace manager.
struct DomainWorkspaceAuthorityClient {
    let store: DomainWorkspaceStore
    let windowID: Int

    /// Called just before a working document goes to the runtime, with the revision it is meant to get and
    /// the digest of the bytes sent. Encoding the same model again can give different bytes.
    typealias WillSend = @MainActor @Sendable (_ revision: UInt64, _ digest: String) -> Void

    func snapshot() async -> DomainWorkspaceCatalogSnapshot {
        await store.snapshot()
    }

    func canonicalWorkspaceSnapshot(_ workspaceID: UUID) async -> DomainWorkspaceSnapshot? {
        await store.canonicalWorkspaceSnapshot(workspaceID)
    }

    /// Awaited read-registration seam for current app state. Unlike create/replace/save, this is
    /// transient and therefore also supports ephemeral and focused-test workspaces.
    func registerForRead(
        _ workspace: WorkspaceModel,
        fileURL: URL
    ) async throws -> DomainWorkspaceSnapshot {
        #if DEBUG
            let startMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        let document = try document(for: workspace, fileURL: fileURL)
        #if DEBUG
            let encodedMS = startMS.map { _ in WorkspaceRestorePerfLog.timestampMS() }
        #endif
        let snapshot = await store.registerReadDocument(document)
        #if DEBUG
            if let startMS, let encodedMS {
                let endMS = WorkspaceRestorePerfLog.timestampMS()
                WorkspaceRestorePerfLog.timedEvent(
                    "domainRead.registration",
                    durationMS: endMS - startMS,
                    bytes: document.documentBytes.count,
                    fields: [
                        "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                        "windowID": "\(windowID)",
                        "tabs": "\(document.metadata.contexts.count)",
                        "encodeDuration": WorkspaceRestorePerfLog.formatMS(encodedMS - startMS),
                        "runtimeDuration": WorkspaceRestorePerfLog.formatMS(endMS - encodedMS)
                    ]
                )
            }
        #endif
        return snapshot
    }

    func create(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        operationID: UUID = UUID(),
        willSend: WillSend = { _, _ in }
    ) async throws -> DomainCommandOutcome {
        let document = try document(for: workspace, fileURL: fileURL)
        await willSend(1, document.contentDigest)
        let envelope = DomainWorkspaceCommandEnvelope(
            operationID: operationID,
            expectedCatalogRevision: nil,
            expectedWorkspaceRevision: 0,
            origin: .appPresentation(windowID: windowID),
            command: .createWorkspace(document)
        )
        let first = await executeStable(envelope)
        guard first.disposition == .conflict,
              first.errorCode == .stateConflict,
              first.diagnostic == "durable_create_conflict"
              || first.diagnostic == "catalog_revision_mismatch",
              !Task.isCancelled
        else { return first }
        // The authority refreshes its durable catalog before returning a catalog-only conflict.
        // Retry the identical envelope once so the operation ID remains idempotent while work is bounded.
        return await executeStable(envelope)
    }

    func replaceWorking(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedWorkspaceRevision: UInt64,
        operationID: UUID = UUID(),
        conflictRecoveryPolicy: DomainWorkspaceConflictRecoveryPolicy? = nil,
        willSend: WillSend = { _, _ in }
    ) async throws -> DomainCommandOutcome {
        let document = try document(for: workspace, fileURL: fileURL)
        await willSend(expectedWorkspaceRevision &+ 1, document.contentDigest)
        return await executeStable(.init(
            operationID: operationID,
            expectedWorkspaceRevision: expectedWorkspaceRevision,
            conflictRecoveryPolicy: conflictRecoveryPolicy,
            origin: .appPresentation(windowID: windowID),
            command: .replaceWorkingDocument(document)
        ))
    }

    /// `didCommit` gets the answer about the working document, before the file is written.
    func save(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedWorkspaceRevision: UInt64,
        expectedContentDigest: String?,
        operationIDs: DomainWorkspaceSaveOperationIDs = .init(),
        willSend: WillSend = { _, _ in },
        didCommit: @MainActor @Sendable (DomainCommandOutcome) -> Void = { _ in }
    ) async throws -> DomainCommandOutcome {
        let document = try document(for: workspace, fileURL: fileURL)
        var saveRevision = expectedWorkspaceRevision
        if document.contentDigest != expectedContentDigest {
            await willSend(expectedWorkspaceRevision &+ 1, document.contentDigest)
            let working = await executeStable(.init(
                operationID: operationIDs.working,
                expectedWorkspaceRevision: expectedWorkspaceRevision,
                origin: .appPresentation(windowID: windowID),
                command: .replaceWorkingDocument(document)
            ))
            guard working.isSuccessfulDomainMutation else { return working }
            await didCommit(working)
            saveRevision = working.after?.workingRevision
                ?? working.workspace?.revisions.workingRevision
                ?? saveRevision
        }
        return await executeStable(.init(
            operationID: operationIDs.saved,
            expectedWorkspaceRevision: saveRevision,
            origin: .appPresentation(windowID: windowID),
            command: .saveWorkspaceDocument(workspaceID: workspace.id)
        ))
    }

    /// Saves one exact captured document without rebasing it after any durable or
    /// external conflict. Used by operations whose preflight authority must remain their authority.
    func saveFailClosed(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedWorkspaceRevision: UInt64,
        expectedContentDigest: String,
        operationIDs: DomainWorkspaceSaveOperationIDs = .init(),
        willSend: WillSend = { _, _ in }
    ) async throws -> DomainWorkspaceFailClosedSaveOutcome {
        let document = try document(for: workspace, fileURL: fileURL)
        var saveRevision = expectedWorkspaceRevision
        var workingOutcome: DomainCommandOutcome?
        if document.contentDigest != expectedContentDigest {
            await willSend(expectedWorkspaceRevision &+ 1, document.contentDigest)
            let working = await executeStable(.init(
                operationID: operationIDs.working,
                expectedWorkspaceRevision: expectedWorkspaceRevision,
                conflictRecoveryPolicy: .failClosed,
                origin: .appPresentation(windowID: windowID),
                command: .replaceWorkingDocument(document)
            ))
            workingOutcome = working
            guard working.isSuccessfulDomainMutation else {
                return DomainWorkspaceFailClosedSaveOutcome(
                    working: working,
                    saved: nil
                )
            }
            saveRevision = working.after?.workingRevision
                ?? working.workspace?.revisions.workingRevision
                ?? saveRevision
        }
        let saved = await executeStable(.init(
            operationID: operationIDs.saved,
            expectedWorkspaceRevision: saveRevision,
            conflictRecoveryPolicy: .failClosed,
            origin: .appPresentation(windowID: windowID),
            command: .saveWorkspaceDocument(workspaceID: workspace.id)
        ))
        return DomainWorkspaceFailClosedSaveOutcome(
            working: workingOutcome,
            saved: saved
        )
    }

    func delete(
        workspaceID: UUID,
        expectedCatalogRevision: UInt64?,
        expectedWorkspaceRevision: UInt64?,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await executeStable(.init(
            operationID: operationID,
            expectedCatalogRevision: expectedCatalogRevision,
            expectedWorkspaceRevision: expectedWorkspaceRevision,
            origin: .appPresentation(windowID: windowID),
            command: .deleteWorkspace(workspaceID: workspaceID)
        ))
    }

    func reloadExternalChanges() async -> DomainWorkspaceCatalogSnapshot {
        await store.reloadExternalChanges()
        return await store.snapshot()
    }

    func reloadExternalChanges(only workspaceID: UUID) async -> DomainWorkspaceCatalogSnapshot {
        await store.reloadExternalChanges(only: workspaceID)
        return await store.snapshot()
    }

    private func document(for workspace: WorkspaceModel, fileURL: URL) throws -> DomainWorkspaceDocument {
        let bytes = try JSONEncoder().encode(workspace)
        return try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: fileURL)
    }

    /// Retries only the exact same envelope. A changed CAS expectation or payload is a new
    /// logical operation and must receive a new operation ID from the caller.
    private func executeStable(
        _ envelope: DomainWorkspaceCommandEnvelope
    ) async -> DomainCommandOutcome {
        let first = await store.execute(envelope)
        guard first.disposition == .failed,
              first.errorCode == .lockTimedOut || first.errorCode == .cancelled,
              !Task.isCancelled else { return first }
        await Task.yield()
        return await store.execute(envelope)
    }
}

private extension DomainCommandOutcome {
    var isSuccessfulDomainMutation: Bool {
        disposition == .applied || disposition == .unchanged || disposition == .deduplicated
    }
}

/// MainActor-only projection of immutable runtime snapshots into the existing app view model graph.
/// Active-window choice is deliberately resolved here; it is never persisted as domain routing truth.
@MainActor
final class DomainWorkspacePresentationBridge {
    private weak var workspaceManager: WorkspaceManagerViewModel?
    private let client: DomainWorkspaceAuthorityClient
    private var subscriptionTask: Task<Void, Never>?
    private var didCompleteInitialProjection = false
    private var initialProjectionWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastPublicationSequence: UInt64 = 0
    #if DEBUG
        private var defaultWorkspaceCreationWillBeginHandlerForTesting:
            (@MainActor (UUID) async -> Void)?
        private var eventWillBeginHandlerForTesting:
            (@MainActor (DomainWorkspaceEvent) async -> Void)?
    #endif
    private var projectedHealth: [UUID: DomainAuthorityHealth] = [:]
    private var projectedModels: [UUID: WorkspaceModel] = [:]

    init(workspaceManager: WorkspaceManagerViewModel, client: DomainWorkspaceAuthorityClient) {
        self.workspaceManager = workspaceManager
        self.client = client
    }

    deinit {
        subscriptionTask?.cancel()
    }

    func stop() {
        subscriptionTask?.cancel()
        subscriptionTask = nil
        completeInitialProjection()
        projectedHealth.removeAll(keepingCapacity: false)
        projectedModels.removeAll(keepingCapacity: false)
    }

    #if DEBUG
        var hasActiveSubscriptionForTesting: Bool {
            subscriptionTask != nil
        }

        func waitUntilProjected(
            through publicationSequence: UInt64,
            timeout: Duration = .seconds(5)
        ) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            repeat {
                if lastPublicationSequence >= publicationSequence {
                    return true
                }
                do {
                    try await Task.sleep(nanoseconds: 10_000_000)
                } catch {
                    return false
                }
            } while clock.now < deadline
            return lastPublicationSequence >= publicationSequence
        }

        func suppressSelfEchoForTesting(_ event: DomainWorkspaceEvent) async -> Bool {
            await suppressSelfEcho(for: event)
        }

        func setDefaultWorkspaceCreationWillBeginHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            defaultWorkspaceCreationWillBeginHandlerForTesting = handler
        }

        /// Pauses event consumption before the echo check, so a test can commit from another
        /// window while this window still holds the event it has not handled yet.
        func setEventWillBeginHandlerForTesting(
            _ handler: (@MainActor (DomainWorkspaceEvent) async -> Void)?
        ) {
            eventWillBeginHandlerForTesting = handler
        }
    #endif

    func awaitInitialProjection() async {
        if didCompleteInitialProjection {
            return
        }
        await withCheckedContinuation { initialProjectionWaiters.append($0) }
    }

    private func completeInitialProjection() {
        guard !didCompleteInitialProjection else { return }
        didCompleteInitialProjection = true
        let waiters = initialProjectionWaiters
        initialProjectionWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func start() {
        guard subscriptionTask == nil else { return }
        subscriptionTask = Task { [weak self, client] in
            let subscription = await client.store.subscribe()
            guard subscription.snapshot.isBootstrapped else {
                self?.completeInitialProjection()
                return
            }
            if let self {
                await projectInitial(subscription.snapshot)
                completeInitialProjection()
            }
            for await event in subscription.events {
                guard !Task.isCancelled, let self else { return }
                await self.consume(event)
            }
        }
    }

    private func projectInitial(_ snapshot: DomainWorkspaceCatalogSnapshot) async {
        var initial = snapshot
        if initial.workspaces.isEmpty,
           let candidate = workspaceManager?.runtimeOwnedDefaultWorkspaceCandidate()
        {
            let fileURL = workspaceManager?.workspaceFileURL(for: candidate)
            if let fileURL {
                do {
                    #if DEBUG
                        if let handler = defaultWorkspaceCreationWillBeginHandlerForTesting {
                            await handler(candidate.id)
                        }
                    #endif
                    let outcome = try await client.create(candidate, fileURL: fileURL)
                    if !outcome.isSuccessfulDomainMutation {
                        workspaceManager?.reportDomainAuthorityIssue(outcome, operation: "create_default")
                    }
                } catch {
                    workspaceManager?.reportDomainAuthorityFailure(
                        error,
                        workspaceID: candidate.id,
                        operation: "create_default"
                    )
                }
                initial = await client.snapshot()
            }
        }
        project(initial, force: true)
    }

    private func consume(_ event: DomainWorkspaceEvent) async {
        guard event.sequence > lastPublicationSequence else { return }
        #if DEBUG
            if let handler = eventWillBeginHandlerForTesting {
                await handler(event)
            }
        #endif
        let gap = lastPublicationSequence != 0 && event.sequence != lastPublicationSequence &+ 1
        if !gap, await suppressSelfEcho(for: event) {
            return
        }
        let snapshot = await client.snapshot()
        project(
            snapshot,
            force: gap || event.kind == .externalReloaded
        )
    }

    /// The originating window already applied its command outcome (revisions + digest) via
    /// `applyDomainAuthorityOutcome`, so echoing its own commit back through a full catalog
    /// snapshot plus a MainActor document decode would only amplify every capture by W windows.
    /// Bookkeeping is refreshed from a single-workspace snapshot instead.
    private func suppressSelfEcho(for event: DomainWorkspaceEvent) async -> Bool {
        let suppressibleKinds: Set<DomainWorkspaceEventKind> = [
            .workingStateCommitted, .savedDocumentCommitted, .operationDeduplicated
        ]
        guard case let .appPresentation(originWindowID) = event.origin,
              originWindowID == client.windowID,
              suppressibleKinds.contains(event.kind),
              let workspaceID = event.workspaceID,
              projectedModels[workspaceID] != nil,
              let workspace = await client.canonicalWorkspaceSnapshot(workspaceID),
              workspace.health.acceptsMutations,
              let model = workspaceManager?.workspace(withID: workspaceID)
        else { return false }
        // The echo names the working revision this window's own commit produced. If another window
        // has committed since, the current document is newer than the echo and carries that window's
        // change, which was never projected here. Recording it as already projected would skip its
        // tab list, so hand it to the normal projection path instead.
        if let committedRevisions = event.revisions,
           committedRevisions.workingRevision != workspace.revisions.workingRevision
        {
            return false
        }
        // A same-window commit can be accepted just before a newer local edit is captured. Keep the
        // local model in both the manager and bridge cache: advancing the baseline below lets the
        // newer edit commit from the accepted revision, and explicit failed-save reconciliation
        // remains responsible for authoritative replacement when a two-phase cleanup save does not
        // complete. The outcome does not depend on re-encoding the model to compare digests.
        projectedModels[workspaceID] = model
        projectedHealth[workspaceID] = workspace.health
        workspaceManager?.applyDomainAuthorityBaseline(
            workspaceID: workspaceID,
            revisions: workspace.revisions,
            digest: workspace.document.contentDigest,
            health: workspace.health,
            catalogRevision: event.catalogRevision
        )
        workspaceManager?.forgetOlderDocuments()
        lastPublicationSequence = event.sequence
        return true
    }

    private func project(_ snapshot: DomainWorkspaceCatalogSnapshot, force: Bool) {
        guard snapshot.isBootstrapped,
              snapshot.publicationSequence >= lastPublicationSequence
        else { return }
        let nextDigests = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
            ($0.document.workspaceID, $0.document.contentDigest)
        })
        let nextHealth = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
            ($0.document.workspaceID, $0.health)
        })
        let revisions = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
            ($0.document.workspaceID, $0.revisions)
        })
        let changedIDs = Set(snapshot.workspaces.compactMap { workspace -> UUID? in
            // This window can have a base for a workspace it has just created. It still needs the projection.
            projectedModels[workspace.document.workspaceID] != nil
                && workspaceManager?.baseDigest(of: workspace.document.workspaceID) == workspace.document.contentDigest
                ? nil
                : workspace.document.workspaceID
        })
        let removedIDs = Set(projectedModels.keys).subtracting(nextDigests.keys)
        let requiresModelProjection = !changedIDs.isEmpty
            || !removedIDs.isEmpty
            || (force && projectedModels.isEmpty && !snapshot.workspaces.isEmpty)
        guard requiresModelProjection else {
            projectedHealth = nextHealth
            lastPublicationSequence = snapshot.publicationSequence
            workspaceManager?.applyDomainAuthorityMetadataProjection(
                revisionsByWorkspaceID: revisions,
                digestsByWorkspaceID: nextDigests,
                healthByWorkspaceID: nextHealth,
                catalogHealth: snapshot.health,
                catalogRevision: snapshot.catalogRevision,
                publicationSequence: snapshot.publicationSequence
            )
            return
        }

        var nextModels = projectedModels
        // An unchanged authority document can lag the manager's pending local edits.
        // Reusing the manager's model keeps the cached copy from overwriting those edits.
        for workspace in snapshot.workspaces where !changedIDs.contains(workspace.document.workspaceID) {
            let workspaceID = workspace.document.workspaceID
            if let local = workspaceManager?.workspace(withID: workspaceID) {
                nextModels[workspaceID] = local
            }
        }
        for workspaceID in removedIDs {
            nextModels.removeValue(forKey: workspaceID)
            workspaceManager?.forgetDocuments(of: workspaceID)
        }
        do {
            for workspace in snapshot.workspaces where changedIDs.contains(workspace.document.workspaceID) {
                nextModels[workspace.document.workspaceID] = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: workspace.document.documentBytes,
                    fileURL: workspace.document.fileURL
                )
            }
        } catch {
            workspaceManager?.reportDomainProjectionFailure(error)
            return
        }

        let decoded = snapshot.workspaces.compactMap {
            nextModels[$0.document.workspaceID]
        }
        guard decoded.count == snapshot.workspaces.count else {
            workspaceManager?.reportDomainProjectionFailure(DomainProjectionError.incompleteSnapshot)
            return
        }
        projectedModels = nextModels
        projectedHealth = nextHealth
        lastPublicationSequence = snapshot.publicationSequence
        workspaceManager?.applyDomainWorkspaceProjection(
            decoded,
            fileURLsByWorkspaceID: Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                ($0.document.workspaceID, $0.document.fileURL)
            }),
            revisionsByWorkspaceID: revisions,
            digestsByWorkspaceID: nextDigests,
            healthByWorkspaceID: nextHealth,
            catalogHealth: snapshot.health,
            catalogRevision: snapshot.catalogRevision,
            preferredActiveWorkspaceID: workspaceManager?.activeWorkspaceID,
            publicationSequence: snapshot.publicationSequence
        )
    }
}

private enum DomainProjectionError: LocalizedError {
    case incompleteSnapshot

    var errorDescription: String? {
        "Runtime workspace projection was incomplete; the previous complete snapshot was retained."
    }
}
