import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptShared

struct WorkspaceFileEditHost: FileEditHost {
    enum Target {
        case existing(WorkspaceFileRecord)
        case create(path: String)
    }

    let mutationService: WorkspaceFileMutationService
    let target: Target
    let lookupRootScope: WorkspaceLookupRootScope
    let createPathResolutionPolicy: WorkspaceFileCreatePathResolutionPolicy
    /// The files selected in the call's own tab. A relative path of a new file prefers their folder.
    let selectedPaths: [String]
    let mutationRootMappings: [DomainMutationPhysicalRootMapping]
    let previewReadTimeout: Duration
    private let created = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// The path of the file that this host created, or `nil` if the workspace has no such file.
    var createdPath: String? {
        created.withLock { $0 }
    }

    init(
        store: WorkspaceFileContextStore,
        target: Target,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        createPathResolutionPolicy: WorkspaceFileCreatePathResolutionPolicy = .literalPreferredIfStronger,
        selectedPaths: [String] = [],
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = [],
        previewReadTimeout: Duration = MCPTimeoutPolicy.boundedToolExecutionDeadline
    ) {
        mutationService = WorkspaceFileMutationService(store: store)
        self.target = target
        self.lookupRootScope = lookupRootScope
        self.createPathResolutionPolicy = createPathResolutionPolicy
        self.selectedPaths = selectedPaths
        self.mutationRootMappings = mutationRootMappings
        self.previewReadTimeout = previewReadTimeout
    }

    func fileExists(path _: String) async -> Bool {
        if case .existing = target {
            return true
        }
        return false
    }

    func readText(path _: String) async throws -> String {
        guard case let .existing(file) = target else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Cannot read a missing file before creation.")
        }
        let content: String?
        do {
            content = try await MCPToolExecutionWatchdog.execute(
                deadline: previewReadTimeout,
                cancellationGrace: .zero,
                cleanupDisposition: .detachAndSettle
            ) {
                try await mutationService.readText(file: file)
            }
        } catch is MCPToolExecutionWatchdogError {
            throw MCPMutationRetryableFailure.applyEditsReadBusy()
        }
        guard let content else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                "The resolved file is no longer present or readable."
            )
        }
        return content
    }

    func writeTextIfUnchanged(path _: String, content: String, expectedOriginalText: String) async throws {
        guard case let .existing(file) = target else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Approved writes require an existing file.")
        }
        try Task.checkCancellation()
        try await mutationService.overwriteIfUnchanged(
            file: file,
            content: content,
            expectedOriginalContent: expectedOriginalText,
            mutationRootMappings: mutationRootMappings
        )
    }

    func writeText(path _: String, content: String, overwrite: Bool) async throws {
        switch target {
        case let .existing(file):
            guard overwrite else {
                throw FileManagerError.fileSystemServiceNotFoundWithContext("Existing file write requires overwrite semantics.")
            }
            try Task.checkCancellation()
            try await mutationService.overwrite(
                file: file,
                content: content,
                mutationRootMappings: mutationRootMappings
            )

        case let .create(path):
            try Task.checkCancellation()
            let result = try await mutationService.createFileWithPostcondition(
                userPath: path,
                content: content,
                rootScope: lookupRootScope,
                selectedFileFullPaths: (path as NSString).expandingTildeInPath.hasPrefix("/")
                    ? [] : Set(StoredSelectionPathNormalization.standardizedPaths(selectedPaths)),
                pathResolutionPolicy: createPathResolutionPolicy,
                mutationRootMappings: mutationRootMappings
            )
            created.withLock { $0 = result.materializedFile?.standardizedFullPath }
        }
    }
}
