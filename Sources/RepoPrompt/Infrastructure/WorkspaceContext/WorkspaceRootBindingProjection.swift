import Foundation
import RepoPromptDomainRuntime

struct WorkspaceRootBindingProjection: Equatable {
    let sessionID: UUID
    let replacementsByLogicalRootPath: [String: BoundRoot]
    private let visibleLogicalRoots: [WorkspaceRootRef]
    private let lookupPhysicalRootPaths: Set<String>

    struct BoundRoot: Equatable {
        let logicalRoot: WorkspaceRootRef
        let physicalRoot: WorkspaceRootRef
        let binding: AgentSessionWorktreeBinding
        let sessionRootAuthorization: WorkspaceSessionRootAuthorization?

        init(
            logicalRoot: WorkspaceRootRef,
            physicalRoot: WorkspaceRootRef,
            binding: AgentSessionWorktreeBinding,
            sessionRootAuthorization: WorkspaceSessionRootAuthorization? = nil
        ) {
            self.logicalRoot = logicalRoot
            self.physicalRoot = physicalRoot
            self.binding = binding
            self.sessionRootAuthorization = sessionRootAuthorization
        }
    }

    init(
        sessionID: UUID,
        boundRoots: [BoundRoot],
        visibleLogicalRoots: [WorkspaceRootRef] = [],
        lookupPhysicalRootPaths: Set<String>? = nil
    ) {
        self.sessionID = sessionID
        var replacements: [String: BoundRoot] = [:]
        for boundRoot in boundRoots {
            replacements[boundRoot.logicalRoot.standardizedFullPath] = boundRoot
        }
        replacementsByLogicalRootPath = replacements
        self.visibleLogicalRoots = visibleLogicalRoots.isEmpty
            ? boundRoots.map(\.logicalRoot)
            : visibleLogicalRoots
        self.lookupPhysicalRootPaths = lookupPhysicalRootPaths
            ?? Set(boundRoots.map(\.physicalRoot.standardizedFullPath))
    }

    static func logicalAbsolutePath(
        forPhysicalPath rawPath: String,
        binding: AgentSessionWorktreeBinding
    ) -> String? {
        let physicalRoot = StandardizedPath.absolute((binding.worktreeRootPath as NSString).expandingTildeInPath)
        let logicalRoot = StandardizedPath.absolute((binding.logicalRootPath as NSString).expandingTildeInPath)
        let physicalPath = StandardizedPath.absolute((rawPath as NSString).expandingTildeInPath)
        guard physicalPath == physicalRoot || physicalPath.hasPrefix(physicalRoot + "/") else { return nil }
        guard physicalPath != physicalRoot else { return logicalRoot }
        let relative = String(physicalPath.dropFirst(physicalRoot.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return StandardizedPath.join(
            standardizedRoot: logicalRoot,
            standardizedRelativePath: relative
        )
    }

    var isEmpty: Bool {
        replacementsByLogicalRootPath.isEmpty
    }

    var logicalRootPaths: Set<String> {
        Set(replacementsByLogicalRootPath.keys)
    }

    var physicalRootPaths: Set<String> {
        Set(replacementsByLogicalRootPath.values.map(\.physicalRoot.standardizedFullPath))
    }

    var canonicalRootPaths: Set<String> {
        Set(visibleLogicalRoots.map(\.standardizedFullPath)).subtracting(logicalRootPaths)
    }

    var lookupRootScope: WorkspaceLookupRootScope {
        .validatedSessionBoundWorkspace(
            canonicalRoots: Set(visibleLogicalRootRefs.filter {
                canonicalRootPaths.contains($0.standardizedFullPath)
            }),
            physicalRoots: Set(physicalRootRefs.filter {
                lookupPhysicalRootPaths.contains($0.standardizedFullPath)
            })
        )
    }

    var isFullyMaterialized: Bool {
        lookupPhysicalRootPaths == physicalRootPaths
    }

    var logicalRootRefs: [WorkspaceRootRef] {
        replacementsByLogicalRootPath.values
            .map(\.logicalRoot)
            .sorted { $0.standardizedFullPath < $1.standardizedFullPath }
    }

    var visibleLogicalRootRefs: [WorkspaceRootRef] {
        visibleLogicalRoots.sorted { $0.standardizedFullPath < $1.standardizedFullPath }
    }

    var physicalRootRefs: [WorkspaceRootRef] {
        Array(Set(replacementsByLogicalRootPath.values.map(\.physicalRoot)))
            .sorted { $0.standardizedFullPath < $1.standardizedFullPath }
    }

    var boundRootsForMetadata: [BoundRoot] {
        replacementsByLogicalRootPath.values.sorted { lhs, rhs in
            if lhs.logicalRoot.standardizedFullPath != rhs.logicalRoot.standardizedFullPath {
                return lhs.logicalRoot.standardizedFullPath < rhs.logicalRoot.standardizedFullPath
            }
            if lhs.physicalRoot.standardizedFullPath != rhs.physicalRoot.standardizedFullPath {
                return lhs.physicalRoot.standardizedFullPath < rhs.physicalRoot.standardizedFullPath
            }
            return lhs.binding.worktreeID < rhs.binding.worktreeID
        }
    }

    func translateInputPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawPath }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = expanded.hasPrefix("/") ? StandardizedPath.absolute(expanded) : StandardizedPath.relative(expanded)

        if standardized.hasPrefix("/") {
            if let boundRoot = boundRoot(containingPhysicalAbsolutePath: standardized) {
                let physicalRootPath = boundRoot.physicalRoot.standardizedFullPath
                let prefix = Self.projectedInputPrefix(
                    for: standardized,
                    physicalRootPath: physicalRootPath,
                    clientRoots: replacementsByLogicalRootPath.values
                        .filter { $0.physicalRoot.standardizedFullPath == physicalRootPath }
                        .map(\.logicalRoot)
                )
                guard prefix != physicalRootPath else { return standardized }
                return replacePrefix(in: standardized, from: prefix, to: physicalRootPath)
            }
            if let boundRoot = boundRoot(containingLogicalAbsolutePath: standardized) {
                return replacePrefix(
                    in: standardized,
                    from: boundRoot.logicalRoot.standardizedFullPath,
                    to: boundRoot.physicalRoot.standardizedFullPath
                )
            }
            return standardized
        }

        if let aliasTranslated = translateAliasPrefixedRelativePath(standardized) {
            return aliasTranslated
        }
        if isAliasPrefixedToUnboundLogicalRoot(standardized) {
            return rawPath
        }

        let boundRoots = Array(replacementsByLogicalRootPath.values)
        guard boundRoots.count == 1, let boundRoot = boundRoots.first else { return rawPath }
        return StandardizedPath.join(
            standardizedRoot: boundRoot.physicalRoot.standardizedFullPath,
            standardizedRelativePath: standardized
        )
    }

    func translateInputPaths(_ paths: [String]) -> [String] {
        paths.map { translateInputPath($0) }
    }

    func translateSliceInputs(_ slices: [WorkspaceSelectionSliceInput]) -> [WorkspaceSelectionSliceInput] {
        slices.map { input in
            WorkspaceSelectionSliceInput(
                path: translateInputPath(input.path),
                ranges: input.ranges
            )
        }
    }

    func projectedLogicalRootMetadata(forPhysicalPath rawPath: String) -> (rootPath: String, pathWithinRoot: String)? {
        let standardized = StandardizedPath.absolute((rawPath as NSString).expandingTildeInPath)
        guard let boundRoot = boundRoot(containingPhysicalAbsolutePath: standardized) else {
            return nil
        }
        let relative = String(standardized.dropFirst(boundRoot.physicalRoot.standardizedFullPath.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (boundRoot.logicalRoot.standardizedFullPath, StandardizedPath.relative(relative))
    }

    func projectedLogicalPathComponents(forPhysicalPath rawPath: String) -> (root: WorkspaceRootRef, relativePath: String)? {
        let standardized = StandardizedPath.absolute((rawPath as NSString).expandingTildeInPath)
        guard let boundRoot = boundRoot(containingPhysicalAbsolutePath: standardized) else {
            return nil
        }
        let relative = String(standardized.dropFirst(boundRoot.physicalRoot.standardizedFullPath.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (boundRoot.logicalRoot, StandardizedPath.relative(relative))
    }

    func projectedLogicalDisplayPath(forPhysicalPath rawPath: String, display: FilePathDisplay = .relative) -> String? {
        let standardized = StandardizedPath.absolute((rawPath as NSString).expandingTildeInPath)
        guard let boundRoot = boundRoot(containingPhysicalAbsolutePath: standardized) else {
            return nil
        }
        let logicalAbsolute = replacePrefix(
            in: standardized,
            from: boundRoot.physicalRoot.standardizedFullPath,
            to: boundRoot.logicalRoot.standardizedFullPath
        )
        if display == .full {
            return logicalAbsolute
        }
        let relative = String(logicalAbsolute.dropFirst(boundRoot.logicalRoot.standardizedFullPath.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return ClientPathFormatter.displayPath(
            root: boundRoot.logicalRoot,
            relativePath: relative,
            visibleRoots: visibleLogicalRootRefs
        )
    }

    func logicalDisplayPath(forPhysicalPath rawPath: String, display: FilePathDisplay = .relative) -> String {
        projectedLogicalDisplayPath(forPhysicalPath: rawPath, display: display)
            ?? StandardizedPath.absolute((rawPath as NSString).expandingTildeInPath)
    }

    func logicalizeFileTreeSnapshot(_ snapshot: FileTreeSelectionSnapshot) -> FileTreeSelectionSnapshot {
        FileTreeSelectionSnapshot(
            roots: snapshot.roots.map { logicalizeFolderSnapshot($0) },
            selectedFileIDs: snapshot.selectedFileIDs,
            mode: snapshot.mode,
            showFullPaths: snapshot.showFullPaths,
            onlyIncludeRootsWithSelectedFiles: snapshot.onlyIncludeRootsWithSelectedFiles,
            includeLegend: snapshot.includeLegend,
            showCodeMapMarkers: snapshot.showCodeMapMarkers,
            maxDepth: snapshot.maxDepth
        )
    }

    private func logicalizeFolderSnapshot(_ folder: FileTreeFolderSnapshot) -> FileTreeFolderSnapshot {
        let logicalFullPath = projectedLogicalDisplayPath(forPhysicalPath: folder.fullPath, display: .full)
        let logicalStandardizedFullPath = projectedLogicalDisplayPath(forPhysicalPath: folder.standardizedFullPath, display: .full)
        let logicalStandardizedRootPath = projectedLogicalDisplayPath(forPhysicalPath: folder.standardizedRootPath, display: .full)
        let name: String = if let logicalStandardizedRootPath,
                              logicalStandardizedFullPath == logicalStandardizedRootPath,
                              let boundRoot = replacementsByLogicalRootPath[logicalStandardizedRootPath]
        {
            boundRoot.logicalRoot.name
        } else {
            folder.name
        }
        return FileTreeFolderSnapshot(
            id: folder.id,
            name: name,
            fullPath: logicalFullPath ?? folder.fullPath,
            standardizedFullPath: logicalStandardizedFullPath ?? folder.standardizedFullPath,
            standardizedRootPath: logicalStandardizedRootPath ?? folder.standardizedRootPath,
            children: folder.children.map { child in
                switch child {
                case let .folder(childFolder):
                    .folder(logicalizeFolderSnapshot(childFolder))
                case let .file(file):
                    .file(file)
                }
            }
        )
    }

    func logicalizeSelection(_ selection: StoredSelection) -> StoredSelection {
        convertPaths(in: selection) { logicalDisplayPath(forPhysicalPath: $0, display: .full) }
    }

    func physicalizeSelection(_ selection: StoredSelection) -> StoredSelection {
        convertPaths(in: selection) { translateInputPath($0) }
    }

    /// A saved selection in the form that checkout paths can be added to. If a workspace folder lies inside its own
    /// checkout, a saved path can also be the checkout path of another file, so a path that lies in a checkout is
    /// converted. Every other path stays as it was saved.
    func selectionForMergingCheckoutPaths(_ selection: StoredSelection) -> StoredSelection {
        convertPaths(in: selection) { path in
            boundRoot(containingPhysicalAbsolutePath: StandardizedPath.absolute(path)) == nil
                ? path
                : translateInputPath(path)
        }
    }

    /// The converted `selectedPaths` keep their number and order, because the context drawer pairs them with the saved
    /// ones.
    private func convertPaths(in selection: StoredSelection, _ convert: (String) -> String) -> StoredSelection {
        var slices: [String: [LineRange]] = [:]
        for (path, ranges) in selection.slices {
            let converted = convert(path)
            slices[converted] = SliceRangeMath.normalize((slices[converted] ?? []) + ranges)
        }
        return StoredSelection(
            selectedPaths: selection.selectedPaths.map(convert),
            manualCodemapPaths: selection.manualCodemapPaths.map(convert),
            slices: slices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
    }

    private func translateAliasPrefixedRelativePath(_ standardizedRelativePath: String) -> String? {
        switch WorkspaceAliasResolver.resolve(
            userPath: standardizedRelativePath,
            roots: visibleLogicalRootRefs,
            options: RootAliasOptions(requireRemainder: false, allowCompatibilityAlias: true)
        ) {
        case let .bareRoot(root, _):
            guard let boundRoot = replacementsByLogicalRootPath[root.standardizedFullPath] else { return nil }
            return boundRoot.physicalRoot.standardizedFullPath
        case let .prefixed(root, _, remainder):
            guard let boundRoot = replacementsByLogicalRootPath[root.standardizedFullPath] else { return nil }
            return StandardizedPath.join(
                standardizedRoot: boundRoot.physicalRoot.standardizedFullPath,
                standardizedRelativePath: StandardizedPath.relative(remainder)
            )
        case .ambiguous, .notAliasPrefixed:
            return nil
        }
    }

    private func isAliasPrefixedToUnboundLogicalRoot(_ standardizedRelativePath: String) -> Bool {
        switch WorkspaceAliasResolver.resolve(
            userPath: standardizedRelativePath,
            roots: visibleLogicalRootRefs,
            options: RootAliasOptions(requireRemainder: false, allowCompatibilityAlias: true)
        ) {
        case let .bareRoot(root, _), let .prefixed(root, _, _):
            replacementsByLogicalRootPath[root.standardizedFullPath] == nil
        case .ambiguous, .notAliasPrefixed:
            false
        }
    }

    private func boundRoot(containingLogicalAbsolutePath path: String) -> BoundRoot? {
        replacementsByLogicalRootPath.values
            .filter { path == $0.logicalRoot.standardizedFullPath || path.hasPrefix($0.logicalRoot.standardizedFullPath + "/") }
            .max { $0.logicalRoot.standardizedFullPath.count < $1.logicalRoot.standardizedFullPath.count }
    }

    func boundRoot(containingPhysicalAbsolutePath path: String) -> BoundRoot? {
        let matches = boundRootsForMetadata.filter {
            path == $0.physicalRoot.standardizedFullPath || path.hasPrefix($0.physicalRoot.standardizedFullPath + "/")
        }
        guard let longestRootPathLength = matches.map(\.physicalRoot.standardizedFullPath.count).max() else { return nil }
        return matches.first { $0.physicalRoot.standardizedFullPath.count == longestRootPathLength }
    }

    /// The part of an absolute input that stands for the checkout at `physicalRootPath`. A workspace folder can lie
    /// inside its own checkout, so the input can be under both. It is a workspace path then, even if a file exists at
    /// the literal path, because saved paths have that form. If several such folders contain it, the first in lexical
    /// order counts, because `boundRootsForMetadata` picks that one when a path is saved.
    static func projectedInputPrefix(
        for standardizedInput: String,
        physicalRootPath: String,
        clientRoots: [WorkspaceRootRef]
    ) -> String {
        clientRoots
            .map(\.standardizedFullPath)
            .filter {
                StandardizedPath.isDescendant($0, of: physicalRootPath)
                    && StandardizedPath.isDescendant(standardizedInput, of: $0)
            }
            .min() ?? physicalRootPath
    }

    private func replacePrefix(in path: String, from oldRoot: String, to newRoot: String) -> String {
        guard path != oldRoot else { return newRoot }
        let suffix = String(path.dropFirst(oldRoot.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return StandardizedPath.join(standardizedRoot: newRoot, standardizedRelativePath: suffix)
    }
}

struct WorkspaceRootBindingProjectionPreparation {
    let sessionID: UUID
    let bindings: [AgentSessionWorktreeBinding]
    let visibleRoots: [WorkspaceRootRef]
    let logicalRootsByPath: [String: WorkspaceRootRef]
    let ownership: WorkspaceSessionWorktreeOwnershipPreparation
    let startupContext: WorktreeStartupContext?
}

struct WorkspaceRootBindingProjectionMaterializer {
    let store: WorkspaceFileContextStore

    func prepare(
        sessionID: UUID,
        bindings: [AgentSessionWorktreeBinding],
        startupContext: WorktreeStartupContext? = nil,
        initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint] = [:]
    ) async throws -> WorkspaceRootBindingProjectionPreparation {
        let startMS = AgentSelectedFilesDiagnostics.timestampMSIfEnabled()
        AgentSelectedFilesDiagnostics.event(
            "projection.prepare.start",
            fields: [
                "sessionID": AgentSelectedFilesDiagnostics.shortID(sessionID),
                "bindingCount": String(bindings.count),
                "bindingFingerprint": String(AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings).prefix(16))
            ]
        )
        let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
        let preparation = try await prepare(
            sessionID: sessionID,
            bindings: bindings,
            visibleRoots: visibleRoots,
            startupContext: startupContext,
            initializationHintsByBindingID: initializationHintsByBindingID,
            isLookup: false
        )
        AgentSelectedFilesDiagnostics.durationEvent(
            "projection.prepare",
            startMS: startMS,
            fields: [
                "sessionID": AgentSelectedFilesDiagnostics.shortID(sessionID),
                "bindingCount": String(bindings.count),
                "visibleRootCount": String(visibleRoots.count)
            ]
        )
        return preparation
    }

    private func prepare(
        sessionID: UUID,
        bindings: [AgentSessionWorktreeBinding],
        visibleRoots: [WorkspaceRootRef],
        startupContext: WorktreeStartupContext?,
        initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint],
        isLookup: Bool
    ) async throws -> WorkspaceRootBindingProjectionPreparation {
        var visibleRootsByPath: [String: WorkspaceRootRef] = [:]
        for root in visibleRoots {
            guard visibleRootsByPath.updateValue(root, forKey: root.standardizedFullPath) == nil else {
                throw AgentWorkspaceLookupContextResolutionError.unavailableProjection
            }
        }
        var logicalRootsByPath: [String: WorkspaceRootRef] = [:]
        for binding in bindings {
            let logicalPath = StandardizedPath.absolute(
                (binding.logicalRootPath as NSString).expandingTildeInPath
            )
            guard logicalRootsByPath[logicalPath] == nil,
                  let logicalRoot = visibleRootsByPath[logicalPath]
            else {
                throw AgentWorkspaceLookupContextResolutionError.unavailableProjection
            }
            logicalRootsByPath[logicalPath] = logicalRoot
        }

        let ownershipStartMS = AgentSelectedFilesDiagnostics.timestampMSIfEnabled()
        var initializationHintsByPhysicalRootPath: [String: WorkspaceRootMaterializationHint] = [:]
        #if DEBUG
            var receiptProjectionDecision = WorktreeStartupInstrumentation.ReceiptProjectionDecision()
            receiptProjectionDecision.suppliedHintCount = initializationHintsByBindingID.count
            receiptProjectionDecision.allHintKeysMatchedBindings = Set(initializationHintsByBindingID.keys)
                .isSubset(of: Set(bindings.map(\.id)))
        #endif
        for binding in bindings {
            guard let hint = initializationHintsByBindingID[binding.id] else { continue }
            let physicalPath = StandardizedPath.absolute((binding.worktreeRootPath as NSString).expandingTildeInPath)
            let validatedHint = hint.validated(
                matching: binding,
                sessionID: sessionID,
                startupContext: startupContext
            )
            initializationHintsByPhysicalRootPath[physicalPath] = validatedHint
            #if DEBUG
                receiptProjectionDecision.matchedHintCount += 1
                receiptProjectionDecision.validationFallback = receiptProjectionDecision.validationFallback
                    ?? validatedHint.validationFallbackReason
            #endif
        }
        #if DEBUG
            if let startupContext {
                WorktreeStartupInstrumentation.recordReceiptProjectionDecision(
                    correlationID: startupContext.correlationID,
                    decision: receiptProjectionDecision
                )
            }
        #endif
        let bindingFingerprint = AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings)
        // A lookup without bindings releases the owner's worktrees, which is a change of its own.
        let ownership = if isLookup, !bindings.isEmpty {
            try await store.installSessionWorktreeOwnershipForLookup(
                ownerID: sessionID,
                bindingFingerprint: bindingFingerprint,
                physicalRootPaths: bindings.map(\.worktreeRootPath)
            )
        } else {
            try await store.prepareSessionWorktreeOwnership(
                ownerID: sessionID,
                bindingFingerprint: bindingFingerprint,
                physicalRootPaths: bindings.map(\.worktreeRootPath),
                startupContext: startupContext,
                initializationHintsByPhysicalRootPath: initializationHintsByPhysicalRootPath
            )
        }
        AgentSelectedFilesDiagnostics.durationEvent(
            "projection.prepareOwnership",
            startMS: ownershipStartMS,
            fields: [
                "sessionID": AgentSelectedFilesDiagnostics.shortID(sessionID),
                "bindingCount": String(bindings.count),
                "physicalRootCount": String(bindings.map(\.worktreeRootPath).count)
            ]
        )
        return WorkspaceRootBindingProjectionPreparation(
            sessionID: sessionID,
            bindings: bindings,
            visibleRoots: visibleRoots,
            logicalRootsByPath: logicalRootsByPath,
            ownership: ownership,
            startupContext: startupContext
        )
    }

    func commit(
        _ preparation: WorkspaceRootBindingProjectionPreparation
    ) async throws -> WorkspaceRootBindingProjection? {
        let startMS = AgentSelectedFilesDiagnostics.timestampMSIfEnabled()
        let commitOwnershipStartMS = AgentSelectedFilesDiagnostics.timestampMSIfEnabled()
        let records: [WorkspaceSessionWorktreeOwnedRoot]
        do {
            records = try await store.commitSessionWorktreeOwnership(preparation.ownership)
        } catch {
            #if DEBUG
                await store.terminalizeReceiptConsumptionDecision(preparation.ownership)
            #endif
            throw error
        }
        AgentSelectedFilesDiagnostics.durationEvent(
            "projection.commitOwnership",
            startMS: commitOwnershipStartMS,
            fields: [
                "sessionID": AgentSelectedFilesDiagnostics.shortID(preparation.sessionID),
                "recordCount": String(records.count),
                "bindingCount": String(preparation.bindings.count)
            ]
        )
        if let startupContext = preparation.startupContext {
            WorktreeStartupInstrumentation.record(.rootReady, context: startupContext)
        }
        guard !preparation.bindings.isEmpty else { return nil }

        do {
            var recordsByPath: [String: WorkspaceSessionWorktreeOwnedRoot] = [:]
            for record in records {
                if let existing = recordsByPath[record.standardizedPhysicalPath], existing != record {
                    throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(record.standardizedPhysicalPath)
                }
                recordsByPath[record.standardizedPhysicalPath] = record
            }

            var physicalRootsByID: [UUID: WorkspaceRootRef] = [:]
            var boundRoots: [WorkspaceRootBindingProjection.BoundRoot] = []
            for binding in preparation.bindings {
                let logicalPath = StandardizedPath.absolute(
                    (binding.logicalRootPath as NSString).expandingTildeInPath
                )
                guard let logicalRoot = preparation.logicalRootsByPath[logicalPath] else {
                    throw AgentWorkspaceLookupContextResolutionError.unavailableProjection
                }
                let physicalPath = StandardizedPath.absolute(
                    (binding.worktreeRootPath as NSString).expandingTildeInPath
                )
                guard let physicalRecord = recordsByPath[physicalPath] else {
                    throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(physicalPath)
                }
                let physicalRoot: WorkspaceRootRef
                if let existing = physicalRootsByID[physicalRecord.rootID] {
                    guard existing.standardizedFullPath == physicalRecord.standardizedPhysicalPath else {
                        throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(physicalPath)
                    }
                    physicalRoot = existing
                } else {
                    physicalRoot = WorkspaceRootRef(
                        id: physicalRecord.rootID,
                        name: URL(fileURLWithPath: physicalRecord.standardizedPhysicalPath).lastPathComponent,
                        fullPath: physicalRecord.standardizedPhysicalPath
                    )
                    physicalRootsByID[physicalRecord.rootID] = physicalRoot
                }
                boundRoots.append(.init(
                    logicalRoot: logicalRoot,
                    physicalRoot: physicalRoot,
                    binding: binding,
                    sessionRootAuthorization: WorkspaceSessionRootAuthorization(
                        sessionID: preparation.sessionID,
                        ownershipGeneration: preparation.ownership.token.generation,
                        root: physicalRoot,
                        lifetimeID: physicalRecord.lifetimeID
                    )
                ))
            }
            let projection = WorkspaceRootBindingProjection(
                sessionID: preparation.sessionID,
                boundRoots: boundRoots,
                visibleLogicalRoots: preparation.visibleRoots
            )
            AgentSelectedFilesDiagnostics.durationEvent(
                "projection.commit",
                startMS: startMS,
                fields: [
                    "sessionID": AgentSelectedFilesDiagnostics.shortID(preparation.sessionID),
                    "boundRootCount": String(boundRoots.count),
                    "visibleRootCount": String(preparation.visibleRoots.count),
                    "fullyMaterialized": String(projection.isFullyMaterialized)
                ]
            )
            return projection
        } catch {
            // Other lookups may use an installation that this preparation didn't make.
            if !preparation.ownership.reusesInstalledOwnership {
                await store.releaseSessionWorktreeOwnership(ifOwnedBy: preparation.ownership.token)
            }
            throw error
        }
    }

    func abort(_ preparation: WorkspaceRootBindingProjectionPreparation) async {
        await store.abortSessionWorktreeOwnership(preparation.ownership)
    }

    func release(sessionID: UUID) async {
        await store.releaseSessionWorktreeOwnership(ownerID: sessionID)
    }

    func materialize(
        sessionID: UUID,
        bindings: [AgentSessionWorktreeBinding]
    ) async -> WorkspaceRootBindingProjection? {
        await FileSystemService.withContentReadForegroundActivity(kind: .materialization) {
            await materializeWithinForegroundActivity(
                sessionID: sessionID,
                bindings: bindings,
                visibleRoots: nil
            )
        }
    }

    func materialize(
        sessionID: UUID,
        bindings: [AgentSessionWorktreeBinding],
        visibleRoots: [WorkspaceRootRef]
    ) async -> WorkspaceRootBindingProjection? {
        await FileSystemService.withContentReadForegroundActivity(kind: .materialization) {
            await materializeWithinForegroundActivity(
                sessionID: sessionID,
                bindings: bindings,
                visibleRoots: visibleRoots
            )
        }
    }

    private func materializeWithinForegroundActivity(
        sessionID: UUID,
        bindings: [AgentSessionWorktreeBinding],
        visibleRoots suppliedVisibleRoots: [WorkspaceRootRef]?
    ) async -> WorkspaceRootBindingProjection? {
        let startMS = AgentSelectedFilesDiagnostics.timestampMSIfEnabled()
        AgentSelectedFilesDiagnostics.event(
            "projection.materialize.start",
            fields: [
                "sessionID": AgentSelectedFilesDiagnostics.shortID(sessionID),
                "bindingCount": String(bindings.count),
                "bindingFingerprint": String(AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings).prefix(16))
            ]
        )
        #if DEBUG
            let coldStartCollector = WorkspaceFileSearchDebugContext.coldStartCollector
            let materializationStart = WorkspaceFileSearchDebugTiming.now()
            var prepareNanoseconds: UInt64 = 0
            var commitNanoseconds: UInt64 = 0
        #endif
        let visibleRootsStartMS = AgentSelectedFilesDiagnostics.timestampMSIfEnabled()
        let visibleRoots = if let suppliedVisibleRoots {
            suppliedVisibleRoots
        } else {
            await store.rootRefs(scope: .visibleWorkspace)
        }
        AgentSelectedFilesDiagnostics.durationEvent(
            "projection.materialize.visibleRoots",
            startMS: visibleRootsStartMS,
            fields: ["visibleRootCount": String(visibleRoots.count)]
        )
        do {
            #if DEBUG
                let prepareStart = WorkspaceFileSearchDebugTiming.now()
            #endif
            let preparation = try await prepare(
                sessionID: sessionID,
                bindings: bindings,
                visibleRoots: visibleRoots,
                startupContext: nil,
                initializationHintsByBindingID: [:],
                isLookup: true
            )
            #if DEBUG
                prepareNanoseconds = WorkspaceFileSearchDebugTiming.elapsed(
                    since: prepareStart,
                    through: WorkspaceFileSearchDebugTiming.now()
                )
            #endif
            do {
                #if DEBUG
                    let commitStart = WorkspaceFileSearchDebugTiming.now()
                #endif
                let projection = try await commit(preparation)
                #if DEBUG
                    commitNanoseconds = WorkspaceFileSearchDebugTiming.elapsed(
                        since: commitStart,
                        through: WorkspaceFileSearchDebugTiming.now()
                    )
                    coldStartCollector?.recordMaterialization(
                        totalNanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                            since: materializationStart,
                            through: WorkspaceFileSearchDebugTiming.now()
                        ),
                        prepareNanoseconds: prepareNanoseconds,
                        commitNanoseconds: commitNanoseconds
                    )
                #endif
                AgentSelectedFilesDiagnostics.durationEvent(
                    "projection.materialize.complete",
                    startMS: startMS,
                    fields: [
                        "sessionID": AgentSelectedFilesDiagnostics.shortID(sessionID),
                        "bindingCount": String(bindings.count),
                        "result": projection == nil ? "nil" : "projection",
                        "physicalRootCount": String(projection?.physicalRootRefs.count ?? 0)
                    ]
                )
                return projection
            } catch {
                await abort(preparation)
                #if DEBUG
                    coldStartCollector?.recordMaterialization(
                        totalNanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                            since: materializationStart,
                            through: WorkspaceFileSearchDebugTiming.now()
                        ),
                        prepareNanoseconds: prepareNanoseconds,
                        commitNanoseconds: commitNanoseconds
                    )
                #endif
                AgentSelectedFilesDiagnostics.durationEvent(
                    "projection.materialize.commitFailed",
                    startMS: startMS,
                    fields: [
                        "sessionID": AgentSelectedFilesDiagnostics.shortID(sessionID),
                        "bindingCount": String(bindings.count),
                        "error": String(describing: error)
                    ]
                )
                return nil
            }
        } catch {
            #if DEBUG
                coldStartCollector?.recordMaterialization(
                    totalNanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                        since: materializationStart,
                        through: WorkspaceFileSearchDebugTiming.now()
                    ),
                    prepareNanoseconds: prepareNanoseconds,
                    commitNanoseconds: commitNanoseconds
                )
            #endif
            AgentSelectedFilesDiagnostics.durationEvent(
                "projection.materialize.prepareFailed",
                startMS: startMS,
                fields: [
                    "sessionID": AgentSelectedFilesDiagnostics.shortID(sessionID),
                    "bindingCount": String(bindings.count),
                    "error": String(describing: error)
                ]
            )
            return nil
        }
    }
}

struct WorkspaceLookupContext: Equatable {
    let rootScope: WorkspaceLookupRootScope
    let bindingProjection: WorkspaceRootBindingProjection?

    static let visibleWorkspace = WorkspaceLookupContext(rootScope: .visibleWorkspace, bindingProjection: nil)

    /// Converts `path`, as a tool call or a saved selection gives it, to a checkout path. The result must not go through
    /// here again, because a workspace folder can lie inside its own checkout.
    func translateInputPath(_ path: String) -> String {
        bindingProjection?.translateInputPath(path) ?? path
    }

    func translateInputPaths(_ paths: [String]) -> [String] {
        bindingProjection?.translateInputPaths(paths) ?? paths
    }

    func translateSliceInputs(_ slices: [WorkspaceSelectionSliceInput]) -> [WorkspaceSelectionSliceInput] {
        bindingProjection?.translateSliceInputs(slices) ?? slices
    }

    func displayPath(forPhysicalPath path: String, display: FilePathDisplay = .relative) -> String {
        bindingProjection?.logicalDisplayPath(forPhysicalPath: path, display: display) ?? path
    }

    /// Converts `selection`, which has checkout paths, to the workspace paths that a saved selection has.
    func logicalizeSelection(_ selection: StoredSelection) -> StoredSelection {
        bindingProjection?.logicalizeSelection(selection) ?? selection
    }

    /// Converts `selection`, which has workspace paths as saved, to checkout paths, which must not go through here
    /// again, because a workspace folder can lie inside its own checkout.
    func physicalizeSelection(_ selection: StoredSelection) -> StoredSelection {
        bindingProjection?.physicalizeSelection(selection) ?? selection
    }

    func selectionForMergingCheckoutPaths(_ selection: StoredSelection) -> StoredSelection {
        bindingProjection?.selectionForMergingCheckoutPaths(selection) ?? selection
    }

    /// `selection` as saved, but with the workspace path of a file that was saved under its checkout path.
    /// `logicalizeSelection` alone takes every path for a checkout path. In a folder that lies inside its own checkout,
    /// it would turn a saved path into the workspace path of another file.
    func logicalizeSavedSelection(_ selection: StoredSelection) -> StoredSelection {
        logicalizeSelection(selectionForMergingCheckoutPaths(selection))
    }

    func exactFileNamespace(storeRoots: [WorkspaceRootRef]) -> WorkspaceExactFileNamespace {
        guard let bindingProjection else { return .identity(roots: storeRoots) }
        let boundRoots = bindingProjection.boundRootsForMetadata
        let visibleLogicalRoots = bindingProjection.visibleLogicalRootRefs
        var bindings = storeRoots.map { lookupRoot in
            let logicalMatches = boundRoots
                .filter { $0.physicalRoot.standardizedFullPath == lookupRoot.standardizedFullPath }
                .map(\.logicalRoot)
            let canonicalMatch = visibleLogicalRoots.first {
                $0.standardizedFullPath == lookupRoot.standardizedFullPath
            }
            let clientRoots = logicalMatches.isEmpty ? [canonicalMatch ?? lookupRoot] : logicalMatches
            let sortedClientRoots = clientRoots.sorted { $0.standardizedFullPath < $1.standardizedFullPath }
            return WorkspaceExactFileNamespace.RootBinding(
                lookupRoot: lookupRoot,
                lookupRole: logicalMatches.isEmpty ? .canonical : .projectedPhysical,
                clientRoots: sortedClientRoots,
                preferredClientRoot: sortedClientRoots[0]
            )
        }
        let representedPhysicalPaths = Set(storeRoots.map(\.standardizedFullPath))
        let unavailableByPhysicalPath = Dictionary(grouping: boundRoots) {
            $0.physicalRoot.standardizedFullPath
        }
        for physicalPath in unavailableByPhysicalPath.keys.sorted()
            where !representedPhysicalPaths.contains(physicalPath)
        {
            guard let unavailableRoots = unavailableByPhysicalPath[physicalPath] else { continue }
            let lookupRoot = unavailableRoots
                .map(\.physicalRoot)
                .sorted { $0.id.uuidString < $1.id.uuidString }[0]
            var seenLogicalPaths: Set<String> = []
            let clientRoots = unavailableRoots
                .map(\.logicalRoot)
                .sorted { $0.standardizedFullPath < $1.standardizedFullPath }
                .filter { seenLogicalPaths.insert($0.standardizedFullPath).inserted }
            bindings.append(WorkspaceExactFileNamespace.RootBinding(
                lookupRoot: lookupRoot,
                lookupRole: .projectedPhysical,
                clientRoots: clientRoots,
                preferredClientRoot: clientRoots[0]
            ))
        }
        return WorkspaceExactFileNamespace(rootBindings: bindings)
    }

    func domainMutationPhysicalRootMappings(
        store: WorkspaceFileContextStore
    ) async -> [DomainMutationPhysicalRootMapping] {
        await store.rootRefs(scope: rootScope).map { root in
            DomainMutationPhysicalRootMapping(
                canonicalRoot: logicalRoots(forLookupRoot: root)[0].standardizedFullPath,
                physicalRoot: root.standardizedFullPath
            )
        }
    }

    /// The workspace roots that `root` of this lookup stands for, at least one. A bound worktree's folder stands for the
    /// roots that it replaces.
    func logicalRoots(forLookupRoot root: WorkspaceRootRef) -> [WorkspaceRootRef] {
        let boundRoots = bindingProjection?.boundRootsForMetadata.filter {
            $0.physicalRoot.standardizedFullPath == root.standardizedFullPath
        } ?? []
        return boundRoots.isEmpty ? [root] : boundRoots.map(\.logicalRoot)
    }

    /// The worktree that replaces the workspace root `logicalRoot`, if any.
    func worktree(for logicalRoot: WorkspaceRootRef) -> WorkspaceRootBindingProjection.BoundRoot? {
        bindingProjection?.replacementsByLogicalRootPath[logicalRoot.standardizedFullPath]
    }
}
