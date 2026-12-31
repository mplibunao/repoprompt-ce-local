import Foundation
@testable import RepoPromptApp
import XCTest

final class WorkspaceRootBindingProjectionTests: XCTestCase {
    func testSingleBoundRootProjectsRelativeAndLogicalPathsToWorktree() {
        let logicalRoot = WorkspaceRootRef(
            id: UUID(),
            name: "Project",
            fullPath: "/repo/project"
        )
        let physicalRoot = WorkspaceRootRef(
            id: UUID(),
            name: "Project",
            fullPath: "/tmp/worktrees/project-agent"
        )
        let binding = AgentSessionWorktreeBinding(
            id: "binding-1",
            repositoryID: "repo-1",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: "wt-1",
            worktreeRootPath: physicalRoot.fullPath,
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [.init(logicalRoot: logicalRoot, physicalRoot: physicalRoot, binding: binding)]
        )

        XCTAssertEqual(
            projection.translateInputPath("Sources/App.swift"),
            "/tmp/worktrees/project-agent/Sources/App.swift"
        )
        XCTAssertEqual(
            projection.translateInputPath("/repo/project/Sources/App.swift"),
            "/tmp/worktrees/project-agent/Sources/App.swift"
        )
        XCTAssertEqual(
            projection.translateInputPath("Project/Sources/App.swift"),
            "/tmp/worktrees/project-agent/Sources/App.swift"
        )
        XCTAssertEqual(
            projection.translateInputPath("/tmp/worktrees/project-agent/Sources/App.swift"),
            "/tmp/worktrees/project-agent/Sources/App.swift"
        )
        XCTAssertEqual(
            projection.projectedLogicalDisplayPath(forPhysicalPath: "/tmp/worktrees/project-agent/Sources/App.swift"),
            "Sources/App.swift"
        )
        XCTAssertNil(projection.projectedLogicalDisplayPath(forPhysicalPath: "/repo/project/Sources/App.swift"))
    }

    /// `/repo/w` and `/repo/w/deeper` lie inside their own checkout, and the checkout of `/repo/other` lies below both.
    /// Each input loses at most the prefix of a folder that is bound to the deepest checkout containing it.
    /// `/repo/other` lies inside a checkout that isn't its own, so its absolute paths count as paths of that checkout.
    func testNestedInputUsesOnlyClientsOfTheDeepestCheckout() {
        let boundRoots = [
            ("/repo/w/deeper", "/repo"), ("/repo/w", "/repo"), ("/repo/other", "/repo/w/inner")
        ].enumerated().map { index, paths in
            let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Logical\(index)", fullPath: paths.0)
            let physicalRoot = WorkspaceRootRef(id: UUID(), name: "Physical\(index)", fullPath: paths.1)
            return WorkspaceRootBindingProjection.BoundRoot(
                logicalRoot: logicalRoot,
                physicalRoot: physicalRoot,
                binding: Self.binding(logicalRoot: logicalRoot, physicalRoot: physicalRoot, worktreeID: "wt-\(index)")
            )
        }
        let projection = WorkspaceRootBindingProjection(sessionID: UUID(), boundRoots: boundRoots)

        for (input, expected) in [
            ("/repo/File.swift", "/repo/File.swift"),
            ("/repo/w/File.swift", "/repo/File.swift"),
            ("/repo/w/w/File.swift", "/repo/w/File.swift"),
            ("/repo/w", "/repo"),
            ("/repo/wider/F.swift", "/repo/wider/F.swift"),
            ("/repo/w/inner/F.swift", "/repo/w/inner/F.swift"),
            ("/repo/other/F.swift", "/repo/other/F.swift")
        ] {
            XCTAssertEqual(projection.translateInputPath(input), expected, input)
        }
        let savedPath = projection.logicalDisplayPath(forPhysicalPath: "/repo/deeper/F.swift", display: .full)
        XCTAssertEqual(projection.translateInputPath(savedPath), "/repo/deeper/F.swift", savedPath)
    }

    func testProjectedLogicalPathComponentsMapsPhysicalRootItself() throws {
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/repo/project")
        let physicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/tmp/worktrees/project-agent")
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [
                .init(
                    logicalRoot: logicalRoot,
                    physicalRoot: physicalRoot,
                    binding: Self.binding(logicalRoot: logicalRoot, physicalRoot: physicalRoot, worktreeID: "wt-1")
                )
            ]
        )

        let components = try XCTUnwrap(
            projection.projectedLogicalPathComponents(forPhysicalPath: physicalRoot.standardizedFullPath)
        )

        XCTAssertEqual(components.root, logicalRoot)
        XCTAssertEqual(components.relativePath, "")
    }

    func testSingleBoundRootDoesNotStealUnboundRootAlias() {
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/repo/project")
        let docsRoot = WorkspaceRootRef(id: UUID(), name: "Docs", fullPath: "/repo/docs")
        let physicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/tmp/worktrees/project-agent")
        let binding = AgentSessionWorktreeBinding(
            id: "binding-1",
            repositoryID: "repo-1",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: "wt-1",
            worktreeRootPath: physicalRoot.fullPath,
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [.init(logicalRoot: logicalRoot, physicalRoot: physicalRoot, binding: binding)],
            visibleLogicalRoots: [logicalRoot, docsRoot]
        )

        XCTAssertEqual(projection.translateInputPath("Docs/README.md"), "Docs/README.md")
        XCTAssertEqual(
            projection.translateInputPath("Project/Sources/App.swift"),
            "/tmp/worktrees/project-agent/Sources/App.swift"
        )
        XCTAssertEqual(
            projection.projectedLogicalDisplayPath(forPhysicalPath: "/tmp/worktrees/project-agent/Sources/App.swift"),
            "Project/Sources/App.swift"
        )
    }

    func testExactFileNamespaceUsesStableStoreIdentityForSharedPhysicalWorktree() {
        let firstLogical = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/repo/project")
        let secondLogical = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/repo/project-copy")
        let physicalPath = "/tmp/worktrees/shared"
        let storeRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: physicalPath)
        let firstPhysical = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: physicalPath)
        let secondPhysical = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: physicalPath)
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [
                .init(
                    logicalRoot: firstLogical,
                    physicalRoot: firstPhysical,
                    binding: Self.binding(logicalRoot: firstLogical, physicalRoot: firstPhysical, worktreeID: "wt-a")
                ),
                .init(
                    logicalRoot: secondLogical,
                    physicalRoot: secondPhysical,
                    binding: Self.binding(logicalRoot: secondLogical, physicalRoot: secondPhysical, worktreeID: "wt-b")
                )
            ],
            visibleLogicalRoots: [firstLogical, secondLogical]
        )
        let context = WorkspaceLookupContext(rootScope: projection.lookupRootScope, bindingProjection: projection)
        let namespace = context.exactFileNamespace(storeRoots: [storeRoot])

        XCTAssertEqual(namespace.rootBindings.count, 1)
        XCTAssertEqual(namespace.rootBindings[0].lookupRoot.id, storeRoot.id)
        XCTAssertEqual(Set(namespace.rootBindings[0].clientRoots.map(\.id)), Set([firstLogical.id, secondLogical.id]))
        XCTAssertEqual(namespace.rootBindings[0].preferredClientRoot.id, firstLogical.id)
        XCTAssertEqual(
            projection.projectedLogicalPathComponents(forPhysicalPath: physicalPath + "/Sources/App.swift")?.root.id,
            firstLogical.id
        )
    }

    func testExactFileNamespaceRetainsUnavailableNestedWorktreeBinding() {
        let canonicalRoot = WorkspaceRootRef(id: UUID(), name: "Repo", fullPath: "/repo")
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/repo/project")
        let unavailablePhysical = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/tmp/missing-worktree")
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [
                .init(
                    logicalRoot: logicalRoot,
                    physicalRoot: unavailablePhysical,
                    binding: Self.binding(
                        logicalRoot: logicalRoot,
                        physicalRoot: unavailablePhysical,
                        worktreeID: "wt-missing"
                    )
                )
            ],
            visibleLogicalRoots: [canonicalRoot, logicalRoot]
        )
        let context = WorkspaceLookupContext(rootScope: projection.lookupRootScope, bindingProjection: projection)
        let namespace = context.exactFileNamespace(storeRoots: [canonicalRoot])

        XCTAssertEqual(namespace.rootBindings.count, 2)
        let unavailableBinding = namespace.rootBindings.first {
            $0.lookupRoot.standardizedFullPath == unavailablePhysical.standardizedFullPath
        }
        XCTAssertEqual(unavailableBinding?.lookupRole, .projectedPhysical)
        XCTAssertEqual(unavailableBinding?.preferredClientRoot.id, logicalRoot.id)
    }

    func testBoundRootsForMetadataAreDeterministicallySorted() {
        let firstLogical = WorkspaceRootRef(id: UUID(), name: "A", fullPath: "/repo/a")
        let secondLogical = WorkspaceRootRef(id: UUID(), name: "B", fullPath: "/repo/b")
        let firstPhysical = WorkspaceRootRef(id: UUID(), name: "A", fullPath: "/tmp/wt/a")
        let secondPhysical = WorkspaceRootRef(id: UUID(), name: "B", fullPath: "/tmp/wt/b")
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [
                .init(logicalRoot: secondLogical, physicalRoot: secondPhysical, binding: Self.binding(logicalRoot: secondLogical, physicalRoot: secondPhysical, worktreeID: "wt-b")),
                .init(logicalRoot: firstLogical, physicalRoot: firstPhysical, binding: Self.binding(logicalRoot: firstLogical, physicalRoot: firstPhysical, worktreeID: "wt-a"))
            ]
        )

        XCTAssertEqual(projection.boundRootsForMetadata.map(\.logicalRoot.standardizedFullPath), ["/repo/a", "/repo/b"])
        XCTAssertEqual(projection.boundRootsForMetadata.map(\.binding.worktreeID), ["wt-a", "wt-b"])
    }

    func testWorktreeScopeMetadataUsesBindingWorktreeNameForEffectiveName() throws {
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/repo/project")
        let physicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/tmp/worktrees/project-agent")
        let binding = AgentSessionWorktreeBinding(
            id: "binding-1",
            repositoryID: "repo-1",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: "wt-1",
            worktreeRootPath: physicalRoot.fullPath,
            worktreeName: "project-agent",
            branch: "feature/demo",
            visualLabel: "Demo Worktree",
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [.init(logicalRoot: logicalRoot, physicalRoot: physicalRoot, binding: binding)]
        )

        let scope = try XCTUnwrap(ToolResultDTOs.WorktreeScopeDTO.sessionBound(from: projection))
        let mapping = try XCTUnwrap(scope.rootMappings.first)
        let logicalLabel = try XCTUnwrap(WorkspaceLogicalRootIdentity.labels(
            for: [
                WorkspaceLogicalRootIdentity.RootDescriptor(
                    physicalRootID: physicalRoot.id,
                    rootEpoch: WorkspaceCodemapRootEpoch(
                        rootID: logicalRoot.id,
                        rootLifetimeID: physicalRoot.id
                    ),
                    preferredName: logicalRoot.name
                )
            ]
        )[physicalRoot.id])
        XCTAssertEqual(scope.kind, "session_bound_worktree")
        XCTAssertEqual(mapping.logicalRootName, logicalLabel)
        XCTAssertEqual(mapping.logicalRootPath, logicalLabel)
        XCTAssertEqual(mapping.effectiveRootName, "project-agent")
        XCTAssertEqual(mapping.effectiveRootPath, "session-bound")
        XCTAssertEqual(mapping.worktreeID, "wt-1")
        XCTAssertEqual(mapping.branch, "feature/demo")
        XCTAssertEqual(mapping.label, "Demo Worktree")
    }

    func testDuplicateLogicalRootBasenamesProduceStableUniqueNonPhysicalLabels() throws {
        let reusedRootID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001"))
        let firstLifetimeID = try XCTUnwrap(UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000001"))
        let secondLifetimeID = try XCTUnwrap(UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002"))
        let firstEpoch = WorkspaceCodemapRootEpoch(
            rootID: reusedRootID,
            rootLifetimeID: firstLifetimeID
        )
        let secondEpoch = WorkspaceCodemapRootEpoch(
            rootID: reusedRootID,
            rootLifetimeID: secondLifetimeID
        )
        let priorGeneratedLabel = WorkspaceLogicalRootIdentity.label(for: firstEpoch)
        let firstLogical = WorkspaceRootRef(id: UUID(), name: "repo", fullPath: "/canonical/one/repo")
        let secondLogical = WorkspaceRootRef(
            id: UUID(),
            name: priorGeneratedLabel,
            fullPath: "/canonical/two/repo"
        )
        let firstPhysical = WorkspaceRootRef(id: UUID(), name: "secret-one", fullPath: "/private/worktrees/secret-one")
        let secondPhysical = WorkspaceRootRef(
            id: UUID(),
            name: priorGeneratedLabel,
            fullPath: "/private/worktrees/secret-two"
        )
        let repeatedEpochPhysical = WorkspaceRootRef(
            id: UUID(),
            name: "secret-three",
            fullPath: "/private/worktrees/secret-three"
        )
        let descriptors = [
            WorkspaceLogicalRootIdentity.RootDescriptor(
                physicalRootID: firstPhysical.id,
                rootEpoch: firstEpoch,
                preferredName: "repo"
            ),
            WorkspaceLogicalRootIdentity.RootDescriptor(
                physicalRootID: secondPhysical.id,
                rootEpoch: secondEpoch,
                preferredName: priorGeneratedLabel
            ),
            WorkspaceLogicalRootIdentity.RootDescriptor(
                physicalRootID: repeatedEpochPhysical.id,
                rootEpoch: firstEpoch,
                preferredName: "repo"
            )
        ]

        let first = WorkspaceLogicalRootIdentity.labels(for: descriptors)
        let second = WorkspaceLogicalRootIdentity.labels(for: Array(descriptors.reversed()))

        XCTAssertEqual(first, second)
        let firstLabel = "root@aaaaaaaa-0000-0000-0000-000000000001+bbbbbbbb-0000-0000-0000-000000000001"
        let secondLabel = "root@aaaaaaaa-0000-0000-0000-000000000001+bbbbbbbb-0000-0000-0000-000000000002"
        XCTAssertEqual(first[firstPhysical.id], firstLabel)
        XCTAssertEqual(first[repeatedEpochPhysical.id], firstLabel)
        XCTAssertEqual(first[secondPhysical.id], secondLabel)
        XCTAssertNotEqual(firstLabel, secondLabel)
        XCTAssertEqual(priorGeneratedLabel, firstLabel)
        let logicalPaths = try [firstPhysical.id, secondPhysical.id].map { physicalRootID in
            try XCTUnwrap(try WorkspaceCodemapLogicalPresentationPath(
                rootDisplayName: XCTUnwrap(first[physicalRootID]),
                standardizedRelativePath: "Sources/App.swift"
            )).displayPath
        }.sorted()
        XCTAssertEqual(
            logicalPaths,
            [
                "\(firstLabel)/Sources/App.swift",
                "\(secondLabel)/Sources/App.swift"
            ]
        )
        XCTAssertFalse(first.values.contains { $0.contains("/canonical/") || $0.contains("/private/") })

        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [
                .init(
                    logicalRoot: secondLogical,
                    physicalRoot: secondPhysical,
                    binding: Self.binding(
                        logicalRoot: secondLogical,
                        physicalRoot: secondPhysical,
                        worktreeID: "two"
                    )
                ),
                .init(
                    logicalRoot: firstLogical,
                    physicalRoot: firstPhysical,
                    binding: Self.binding(
                        logicalRoot: firstLogical,
                        physicalRoot: firstPhysical,
                        worktreeID: "one"
                    )
                )
            ]
        )
        let scope = try XCTUnwrap(ToolResultDTOs.WorktreeScopeDTO.sessionBound(from: projection))
        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(scope), encoding: .utf8))
        XCTAssertEqual(Set(scope.rootMappings.map(\.logicalRootName)).count, 2)
        XCTAssertFalse(encoded.contains(firstPhysical.standardizedFullPath))
        XCTAssertFalse(encoded.contains(secondPhysical.standardizedFullPath))
        XCTAssertFalse(encoded.contains(firstLogical.standardizedFullPath))
        XCTAssertFalse(encoded.contains(secondLogical.standardizedFullPath))
    }

    func testFileTreeSnapshotIsDisplayedAsLogicalRoot() {
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/repo/project")
        let physicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/tmp/worktrees/project-agent")
        let binding = AgentSessionWorktreeBinding(
            id: "binding-1",
            repositoryID: "repo-1",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: "wt-1",
            worktreeRootPath: physicalRoot.fullPath,
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [.init(logicalRoot: logicalRoot, physicalRoot: physicalRoot, binding: binding)]
        )
        let rootID = UUID()
        let childID = UUID()
        let snapshot = FileTreeSelectionSnapshot(
            roots: [
                FileTreeFolderSnapshot(
                    id: rootID,
                    name: "project-agent",
                    fullPath: "/tmp/worktrees/project-agent",
                    standardizedFullPath: "/tmp/worktrees/project-agent",
                    standardizedRootPath: "/tmp/worktrees/project-agent",
                    children: [
                        .folder(FileTreeFolderSnapshot(
                            id: childID,
                            name: "Sources",
                            fullPath: "/tmp/worktrees/project-agent/Sources",
                            standardizedFullPath: "/tmp/worktrees/project-agent/Sources",
                            standardizedRootPath: "/tmp/worktrees/project-agent",
                            children: []
                        ))
                    ]
                )
            ],
            selectedFileIDs: [],
            mode: "full",
            showFullPaths: false,
            onlyIncludeRootsWithSelectedFiles: false,
            includeLegend: false
        )

        let logicalized = projection.logicalizeFileTreeSnapshot(snapshot)

        XCTAssertEqual(logicalized.roots.first?.name, "Project")
        XCTAssertEqual(logicalized.roots.first?.standardizedFullPath, "/repo/project")
        XCTAssertEqual(logicalized.roots.first?.standardizedRootPath, "/repo/project")
        guard case let .folder(child)? = logicalized.roots.first?.children.first else {
            return XCTFail("Expected logicalized child folder")
        }
        XCTAssertEqual(child.standardizedFullPath, "/repo/project/Sources")
        XCTAssertEqual(child.standardizedRootPath, "/repo/project")
    }

    func testSelectionCanPhysicalizeForLookupThenLogicalizeForPersistence() {
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/repo/project")
        let physicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/tmp/worktrees/project-agent")
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [
                .init(
                    logicalRoot: logicalRoot,
                    physicalRoot: physicalRoot,
                    binding: Self.binding(logicalRoot: logicalRoot, physicalRoot: physicalRoot, worktreeID: "wt-1")
                )
            ]
        )
        let logicalSelection = StoredSelection(
            selectedPaths: ["Sources/App.swift"],
            manualCodemapPaths: ["Sources/Manual.swift"],
            slices: ["Sources/Sliced.swift": [LineRange(start: 3, end: 9)]],
            codemapAutoEnabled: false
        )

        let physicalSelection = projection.physicalizeSelection(logicalSelection)
        XCTAssertEqual(physicalSelection.selectedPaths, ["/tmp/worktrees/project-agent/Sources/App.swift"])
        XCTAssertEqual(
            physicalSelection.manualCodemapPaths,
            ["/tmp/worktrees/project-agent/Sources/Manual.swift"]
        )
        XCTAssertEqual(
            physicalSelection.slices["/tmp/worktrees/project-agent/Sources/Sliced.swift"],
            [LineRange(start: 3, end: 9)]
        )

        let persistedSelection = projection.logicalizeSelection(physicalSelection)
        XCTAssertEqual(persistedSelection.selectedPaths, ["/repo/project/Sources/App.swift"])
        XCTAssertEqual(
            persistedSelection.manualCodemapPaths,
            ["/repo/project/Sources/Manual.swift"]
        )
        XCTAssertEqual(
            persistedSelection.slices["/repo/project/Sources/Sliced.swift"],
            [LineRange(start: 3, end: 9)]
        )

        let mixedAliasSelection = StoredSelection(
            selectedPaths: [
                "/repo/project/Sources/Sliced.swift",
                "/tmp/worktrees/project-agent/Sources/Sliced.swift"
            ],
            slices: [
                "/repo/project/Sources/Sliced.swift": [LineRange(start: 1, end: 20)],
                "/tmp/worktrees/project-agent/Sources/Sliced.swift": [LineRange(start: 5, end: 25)]
            ]
        )
        XCTAssertEqual(
            projection.logicalizeSelection(mixedAliasSelection).slices["/repo/project/Sources/Sliced.swift"],
            [LineRange(start: 1, end: 25)]
        )
        XCTAssertEqual(
            projection.physicalizeSelection(mixedAliasSelection).slices["/tmp/worktrees/project-agent/Sources/Sliced.swift"],
            [LineRange(start: 1, end: 25)]
        )
        // No folder lies inside its own checkout here, so each file keeps the path that it was saved under.
        XCTAssertEqual(projection.selectionForMergingCheckoutPaths(mixedAliasSelection), mixedAliasSelection)
    }

    func testResolverRebuildsCachedProjectionWhenVisibleRootSetChanges() async throws {
        let logicalRootURL = try makeTemporaryRoot(name: "ProjectionCacheLogical")
        let addedRootURL = try makeTemporaryRoot(name: "ProjectionCacheAdded")
        let physicalRootURL = try makeTemporaryRoot(name: "ProjectionCachePhysical")
        let store = WorkspaceFileContextStore()
        let loadedLogicalRoot = try await store.loadRoot(path: logicalRootURL.path)
        let logicalRoot = WorkspaceRootRef(
            id: loadedLogicalRoot.id,
            name: loadedLogicalRoot.name,
            fullPath: loadedLogicalRoot.standardizedFullPath
        )
        let physicalRoot = WorkspaceRootRef(
            id: UUID(),
            name: logicalRoot.name,
            fullPath: physicalRootURL.path
        )
        let sessionID = UUID()
        let source = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: sessionID,
            worktreeBindings: [Self.binding(
                logicalRoot: logicalRoot,
                physicalRoot: physicalRoot,
                worktreeID: "cache-visible-roots"
            )]
        )

        let initial = try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
            source: source,
            visibleRoots: [logicalRoot],
            store: store
        )
        XCTAssertEqual(initial.bindingProjection?.visibleLogicalRootRefs, [logicalRoot])

        let loadedAddedRoot = try await store.loadRoot(path: addedRootURL.path)
        let addedRoot = WorkspaceRootRef(
            id: loadedAddedRoot.id,
            name: loadedAddedRoot.name,
            fullPath: loadedAddedRoot.standardizedFullPath
        )
        let rebuilt = try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
            source: source,
            visibleRoots: [logicalRoot, addedRoot],
            store: store
        )

        XCTAssertEqual(
            try Set(XCTUnwrap(rebuilt.bindingProjection).visibleLogicalRootRefs),
            Set([logicalRoot, addedRoot])
        )
        XCTAssertNotEqual(initial, rebuilt)
    }

    func testMaterializerFailsClosedWhenPhysicalRootCannotBeLoaded() async throws {
        let logicalRootURL = try makeTemporaryRoot(name: "ProjectionLogical")
        try write("let origin = \"base\"\n", to: logicalRootURL.appendingPathComponent("Sources/App.swift"))

        let store = WorkspaceFileContextStore()
        let loadedLogicalRoot = try await store.loadRoot(path: logicalRootURL.path)
        let logicalRoot = WorkspaceRootRef(
            id: loadedLogicalRoot.id,
            name: loadedLogicalRoot.name,
            fullPath: loadedLogicalRoot.standardizedFullPath
        )
        // Reusing the already-loaded logical root as the bound physical root forces
        // `.sessionWorktree` materialization to fail with a different root configuration.
        let unloadablePhysicalRoot = logicalRootURL
        let physicalRoot = WorkspaceRootRef(
            id: UUID(),
            name: logicalRoot.name,
            fullPath: unloadablePhysicalRoot.path
        )
        let binding = Self.binding(logicalRoot: logicalRoot, physicalRoot: physicalRoot, worktreeID: "missing")

        let sessionID = UUID()
        let materializedProjection = await WorkspaceRootBindingProjectionMaterializer(store: store).materialize(
            sessionID: sessionID,
            bindings: [binding]
        )
        let visibleLookup = await store.lookupPath("Sources/App.swift", profile: .uiAssisted, rootScope: .visibleWorkspace)
        let ownership = await store.sessionWorktreeOwnershipDebugSnapshotForTesting()

        XCTAssertNil(materializedProjection)
        XCTAssertNotNil(visibleLookup)
        XCTAssertEqual(ownership.installedOwnerCount, 0)
        XCTAssertEqual(ownership.provisionalOwnerCount, 0)
        XCTAssertEqual(ownership.rootClaimCount, 0)
    }

    func testMaterializerRejectsMissingLogicalRootWithoutSynthesizingIdentity() async throws {
        let loadedRootURL = try makeTemporaryRoot(name: "ProjectionLoadedLogical")
        let missingRootURL = try makeTemporaryRoot(name: "ProjectionMissingLogical")
        let physicalRootURL = try makeTemporaryRoot(name: "ProjectionMissingPhysical")
        let store = WorkspaceFileContextStore()
        let loadedRoot = try await store.loadRoot(path: loadedRootURL.path)
        let missingLogicalRoot = WorkspaceRootRef(
            id: UUID(),
            name: missingRootURL.lastPathComponent,
            fullPath: missingRootURL.path
        )
        let physicalRoot = WorkspaceRootRef(
            id: UUID(),
            name: physicalRootURL.lastPathComponent,
            fullPath: physicalRootURL.path
        )
        let sessionID = UUID()

        let projection = await WorkspaceRootBindingProjectionMaterializer(store: store).materialize(
            sessionID: sessionID,
            bindings: [Self.binding(
                logicalRoot: missingLogicalRoot,
                physicalRoot: physicalRoot,
                worktreeID: "missing-logical"
            )]
        )
        let roots = await store.roots()
        let ownership = await store.sessionWorktreeOwnershipDebugSnapshotForTesting()

        XCTAssertNil(projection)
        XCTAssertEqual(roots.map(\.id), [loadedRoot.id])
        XCTAssertFalse(roots.contains { $0.id == missingLogicalRoot.id || $0.id == physicalRoot.id })
        XCTAssertEqual(ownership.installedOwnerCount, 0)
        XCTAssertEqual(ownership.provisionalOwnerCount, 0)
        XCTAssertEqual(ownership.rootClaimCount, 0)
    }

    func testMaterializerCommitsOwnershipWithoutCodemapDemandOrBuild() async throws {
        let logicalRootURL = try makeTemporaryRoot(name: "ProjectionCommitLogical")
        let physicalRootURL = try makeTemporaryRoot(name: "ProjectionCommitPhysical")
        try write(SwiftFixtureSource.emptyStruct("CommitOnlyType"), to: physicalRootURL.appendingPathComponent("Sources/App.swift"))
        let store = WorkspaceFileContextStore()
        let loadedLogicalRoot = try await store.loadRoot(path: logicalRootURL.path)
        let logicalRoot = WorkspaceRootRef(
            id: loadedLogicalRoot.id,
            name: loadedLogicalRoot.name,
            fullPath: loadedLogicalRoot.standardizedFullPath
        )
        let physicalRoot = WorkspaceRootRef(id: UUID(), name: logicalRoot.name, fullPath: physicalRootURL.path)
        let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
        let sessionID = UUID()
        let preparation = try await materializer.prepare(
            sessionID: sessionID,
            bindings: [Self.binding(logicalRoot: logicalRoot, physicalRoot: physicalRoot, worktreeID: "commit")]
        )

        let projection = try await materializer.commit(preparation)
        let counts = await store.codemapPresentationOperationCountsForTesting()

        XCTAssertNotNil(projection)
        XCTAssertEqual(counts.artifactDemandRequests, 0)
        XCTAssertEqual(counts.presentationFreezeRequests, 0)
        await materializer.release(sessionID: sessionID)
        await store.unloadRoot(id: loadedLogicalRoot.id)
    }

    /// A scope snapshot follows only its own roots. Another owner's worktree that loads and unloads in the
    /// same store leaves it current. Losing its own worktree ends it for good, even when the path loads again.
    func testScopeSnapshotFollowsOnlyItsOwnRoots() async throws {
        let store = WorkspaceFileContextStore()
        let loadedRoot = try await store.loadRoot(path: makeTemporaryRoot(name: "ScopeLogical").path)
        let logicalRoot = WorkspaceRootRef(
            id: loadedRoot.id,
            name: loadedRoot.name,
            fullPath: loadedRoot.standardizedFullPath
        )
        let bindings = try ["own", "other"].map { worktreeID in
            let physicalRoot = try WorkspaceRootRef(
                id: UUID(),
                name: logicalRoot.name,
                fullPath: makeTemporaryRoot(name: "ScopeWorktree-\(worktreeID)").path
            )
            return Self.binding(logicalRoot: logicalRoot, physicalRoot: physicalRoot, worktreeID: worktreeID)
        }
        let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
        let owner = UUID()
        let otherOwner = UUID()
        let ownScope = await materializer.materialize(sessionID: owner, bindings: [bindings[0]])
        let projection = try XCTUnwrap(ownScope)
        let captured = await store.sessionBoundRootScopeValidationSnapshot(
            projection.lookupRootScope,
            expectedPhysicalRoots: projection.physicalRootRefs
        )
        let snapshot = try XCTUnwrap(captured)

        let otherScope = await materializer.materialize(sessionID: otherOwner, bindings: [bindings[1]])
        XCTAssertEqual(otherScope?.isFullyMaterialized, true)
        let isCurrentAfterOtherLoad = await snapshot.isCurrent()
        XCTAssertTrue(isCurrentAfterOtherLoad, "another owner's worktree must not end this scope when it loads")
        await materializer.release(sessionID: otherOwner)
        let isCurrentAfterOtherUnload = await snapshot.isCurrent()
        XCTAssertTrue(isCurrentAfterOtherUnload, "another owner's worktree must not end this scope when it unloads")

        await materializer.release(sessionID: owner)
        let isCurrentAfterLoss = await snapshot.isCurrent()
        XCTAssertFalse(isCurrentAfterLoss, "losing its own worktree must end the scope")
        let reloadedScope = await materializer.materialize(sessionID: owner, bindings: [bindings[0]])
        XCTAssertEqual(reloadedScope?.isFullyMaterialized, true)
        let isCurrentAfterReload = await snapshot.isCurrent()
        XCTAssertFalse(isCurrentAfterReload, "loading the same path again must not bring the scope back")
        await materializer.release(sessionID: owner)
    }

    private static func binding(
        logicalRoot: WorkspaceRootRef,
        physicalRoot: WorkspaceRootRef,
        worktreeID: String
    ) -> AgentSessionWorktreeBinding {
        AgentSessionWorktreeBinding(
            id: "binding-\(worktreeID)",
            repositoryID: "repo-\(worktreeID)",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: worktreeID,
            worktreeRootPath: physicalRoot.fullPath,
            worktreeName: physicalRoot.fullPath.split(separator: "/").last.map(String.init),
            source: "test"
        )
    }

    private func makeTemporaryRoot(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoPromptTests", isDirectory: true)
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }
}
