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

    /// The binding's own ID and label, and the workspace's roots, aren't part of what the lookups share.
    func testEqualLookupsShareOneLoadAndKeepTheirOwnMetadata() async throws {
        let cold = try await makeColdWorktree()
        let relabeled = AgentSessionWorktreeBinding(
            id: "relabeled",
            repositoryID: cold.binding.repositoryID,
            repoKey: cold.binding.repoKey,
            logicalRootPath: cold.binding.logicalRootPath,
            worktreeID: cold.binding.worktreeID,
            worktreeRootPath: cold.binding.worktreeRootPath,
            visualLabel: "Relabeled",
            source: "test"
        )
        let addedRoot = WorkspaceRootRef(id: UUID(), name: "Added", fullPath: "/added")
        let lookups = await holdFirstOfTwoLookups(
            of: cold, secondBinding: relabeled, secondVisibleRoots: [cold.logicalRoot, addedRoot]
        )

        await lookups.gate.open()
        let results = try await results(of: lookups)
        let first = try XCTUnwrap(results.first)
        let second = try XCTUnwrap(results.second)

        // Each load gives the root a new ID.
        XCTAssertEqual(first.physicalRootRefs, second.physicalRootRefs)
        XCTAssertEqual(first.boundRootsForMetadata.map(\.binding), [cold.binding])
        XCTAssertEqual(second.boundRootsForMetadata.map(\.binding), [relabeled])
        XCTAssertEqual(first.visibleLogicalRootRefs, [cold.logicalRoot])
        XCTAssertEqual(Set(second.visibleLogicalRootRefs), [cold.logicalRoot, addedRoot])
    }

    /// The load is still held when either lookup is cancelled, so the cancelled one ends without waiting for it.
    func testCancelledLookupLeavesAnEqualOneAbleToFinish() async throws {
        for cancelsFirst in [true, false] {
            let label = cancelsFirst ? "the loading lookup is cancelled" : "the waiting lookup is cancelled"
            let cold = try await makeColdWorktree()
            let lookups = await holdFirstOfTwoLookups(of: cold)
            let cancelled = cancelsFirst ? lookups.first : lookups.second
            let other = cancelsFirst ? lookups.second : lookups.first

            cancelled.cancel()
            let cancelledResult = try await result(of: cancelled)
            await lookups.gate.open()
            let otherResult = try await result(of: other)

            XCTAssertNil(cancelledResult, label)
            XCTAssertEqual(otherResult?.isFullyMaterialized, true, label)
        }
    }

    /// The second of two worktrees goes missing during the load and is back for a third lookup, which comes while the
    /// failed one still cleans up.
    func testFailedLoadEndsEqualLookupsAndALaterOneLoadsAgain() async throws {
        let secondWorktree = try makeTemporaryRoot(name: "SecondColdWorktree")
        let cold = try await makeColdWorktree(and: secondWorktree)
        let lookups = await holdFirstOfTwoLookups(of: cold)
        let cleanup = await holdCleanup(in: cold.store, description: "The failed lookup cleans up")

        try FileManager.default.removeItem(at: secondWorktree)
        await lookups.gate.open()
        let second = try await result(of: lookups.second)
        await fulfillment(of: [cleanup.started], timeout: 5)
        try FileManager.default.createDirectory(at: secondWorktree, withIntermediateDirectories: true)
        let third = try await result(of: Task { await cold.lookUp() })
        await cleanup.gate.open()
        let first = try await result(of: lookups.first)

        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(third?.isFullyMaterialized, true)
        for root in try XCTUnwrap(third).boundRootsForMetadata {
            let mismatch = try await cold.store.validateSessionRootAuthorization(XCTUnwrap(root.sessionRootAuthorization))
            XCTAssertNil(mismatch)
        }
    }

    /// The owner moves to another worktree while two lookups still wait for the old one.
    func testLookupsOfAReplacedBindingGiveUpAndLeaveTheNewOne() async throws {
        for changesExplicitly in [true, false] {
            let label = changesExplicitly ? "explicit change" : "lookup of the new binding"
            let cold = try await makeColdWorktree()
            let lookups = await holdFirstOfTwoLookups(of: cold)
            let newWorktree = try WorkspaceRootRef(id: UUID(), name: "New", fullPath: makeTemporaryRoot(name: "ColdNew").path)
            let newBinding = Self.binding(logicalRoot: cold.logicalRoot, physicalRoot: newWorktree, worktreeID: "new")

            let replacement: WorkspaceRootBindingProjection? = if changesExplicitly {
                try await cold.materializer.commit(cold.materializer.prepare(sessionID: cold.owner, bindings: [newBinding]))
            } else {
                try await result(of: Task { await cold.lookUp(newBinding) })
            }
            await lookups.gate.open()
            let replaced = try await results(of: lookups)

            XCTAssertNil(replaced.first, label)
            XCTAssertNil(replaced.second, label)
            let authorization = try XCTUnwrap(replacement?.boundRootsForMetadata.first?.sessionRootAuthorization, label)
            let mismatch = await cold.store.validateSessionRootAuthorization(authorization)
            XCTAssertNil(mismatch, label)
        }
    }

    /// The owner is released while two lookups wait, and two more come after that. They share a load of their own, and
    /// the end of the first lookup doesn't end their turn.
    func testLookupsAfterAReleaseDoNotShareTheFateOfEarlierOnes() async throws {
        let cold = try await makeColdWorktree()
        let earlier = await holdFirstOfTwoLookups(of: cold)
        let thirdLoads = expectation(description: "The third lookup joins the load on disk")
        thirdLoads.assertForOverFulfill = false
        let fourthWaits = expectation(description: "The fourth lookup waits for the third")
        fourthWaits.assertForOverFulfill = false
        await cold.store.setRootLoadDidJoinInFlightHandler { _ in thirdLoads.fulfill() }
        await cold.store.setSessionWorktreeLookupDidQueueHandler { _, _ in fourthWaits.fulfill() }

        await cold.materializer.release(sessionID: cold.owner)
        let third = Task { await cold.lookUp() }
        await fulfillment(of: [thirdLoads], timeout: 5)
        let fourth = Task { await cold.lookUp() }
        await fulfillment(of: [fourthWaits], timeout: 5)
        earlier.first.cancel()
        let first = try await result(of: earlier.first)
        await earlier.gate.open()
        let later = try await (result(of: third), result(of: fourth))
        let second = try await result(of: earlier.second)

        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(later.0?.isFullyMaterialized, true)
        XCTAssertEqual(later.1?.isFullyMaterialized, true)
    }

    /// The lookup that waits for a cancelled one has no claim on the worktree yet. It still gives up when the worktree is
    /// unloaded, but the cancelled lookup's own cleanup doesn't end it.
    func testUnloadEndsAWaitingLookupUnlessItIsTheCleanupOfACancelledOne() async throws {
        for unloads in [true, false] {
            let label = unloads ? "unload" : "cleanup"
            let cold = try await makeColdWorktree()
            let lookups = await holdFirstOfTwoLookups(of: cold, afterItsRootIsClaimed: true)
            let worktreeRoot = await cold.store.roots().first { $0.kind == .sessionWorktree }
            let rootID = try XCTUnwrap(worktreeRoot?.id)
            let cleanup = await holdCleanup(in: cold.store, description: "The cancelled lookup cleans up (\(label))")

            lookups.first.cancel()
            await fulfillment(of: [cleanup.started], timeout: 5)
            if unloads {
                await cold.store.unloadRoot(id: rootID)
            }
            await cleanup.gate.open()
            await lookups.gate.open()
            let results = try await results(of: lookups)

            XCTAssertNil(results.first, label)
            XCTAssertEqual(results.second?.isFullyMaterialized, unloads ? nil : true, label)
        }
    }

    /// Without its logical roots, a preparation can't become a projection after it installed or reused its worktree.
    func testFailedProjectionReleasesOnlyAnInstallationOfItsOwn() async throws {
        for reuses in [true, false] {
            let cold = try await makeColdWorktree()
            if reuses {
                let installed = await cold.lookUp()
                XCTAssertEqual(installed?.isFullyMaterialized, true)
            }
            let preparation = try await cold.materializer.prepare(sessionID: cold.owner, bindings: [cold.binding])
            let incomplete = WorkspaceRootBindingProjectionPreparation(
                sessionID: cold.owner,
                bindings: [cold.binding],
                visibleRoots: [cold.logicalRoot],
                logicalRootsByPath: [:],
                ownership: preparation.ownership,
                startupContext: nil
            )

            do {
                _ = try await cold.materializer.commit(incomplete)
                XCTFail("Expected the projection to fail")
            } catch AgentWorkspaceLookupContextResolutionError.unavailableProjection {
                let ownership = await cold.store.sessionWorktreeOwnershipDebugSnapshotForTesting()
                XCTAssertEqual(ownership.installedOwnerCount, reuses ? 1 : 0, "reuses: \(reuses)")
                XCTAssertEqual(ownership.rootClaimCount, reuses ? 1 : 0, "reuses: \(reuses)")
            }
        }
    }

    /// An owner whose worktree isn't loaded yet.
    private struct ColdWorktree {
        let store: WorkspaceFileContextStore
        let owner: UUID
        let worktree: URL
        let visibleRoots: [WorkspaceRootRef]
        let bindings: [AgentSessionWorktreeBinding]

        var logicalRoot: WorkspaceRootRef {
            visibleRoots[0]
        }

        var binding: AgentSessionWorktreeBinding {
            bindings[0]
        }

        var materializer: WorkspaceRootBindingProjectionMaterializer {
            .init(store: store)
        }

        func lookUp(
            _ binding: AgentSessionWorktreeBinding? = nil,
            visibleRoots: [WorkspaceRootRef]? = nil
        ) async -> WorkspaceRootBindingProjection? {
            await materializer.materialize(
                sessionID: owner,
                bindings: binding.map { [$0] } ?? bindings,
                visibleRoots: visibleRoots ?? self.visibleRoots
            )
        }
    }

    private struct HeldLookups {
        let first: Task<WorkspaceRootBindingProjection?, Never>
        let second: Task<WorkspaceRootBindingProjection?, Never>
        let gate: CodemapGraphIndexGate
    }

    /// With a second worktree, each of the two belongs to a workspace root of its own, and the second one loads last.
    private func makeColdWorktree(and secondWorktree: URL? = nil) async throws -> ColdWorktree {
        let store = WorkspaceFileContextStore()
        let worktree = try makeTemporaryRoot(name: "ColdWorktree")
        var visibleRoots: [WorkspaceRootRef] = []
        var bindings: [AgentSessionWorktreeBinding] = []
        for folder in [worktree, secondWorktree].compactMap(\.self) {
            let loadedRoot = try await store.loadRoot(path: makeTemporaryRoot(name: "ColdLogical").path)
            let logicalRoot = WorkspaceRootRef(
                id: loadedRoot.id,
                name: loadedRoot.name,
                fullPath: loadedRoot.standardizedFullPath
            )
            let physicalRoot = WorkspaceRootRef(id: UUID(), name: logicalRoot.name, fullPath: folder.path)
            visibleRoots.append(logicalRoot)
            bindings.append(Self.binding(
                logicalRoot: logicalRoot, physicalRoot: physicalRoot, worktreeID: "cold-\(bindings.count)"
            ))
        }
        let owner = UUID()
        addTeardownBlock { await store.releaseSessionWorktreeOwnership(ownerID: owner) }
        return ColdWorktree(store: store, owner: owner, worktree: worktree, visibleRoots: visibleRoots, bindings: bindings)
    }

    private func closedGate() async -> CodemapGraphIndexGate {
        let gate = CodemapGraphIndexGate()
        await gate.close()
        addTeardownBlock { await gate.open() }
        return gate
    }

    /// Holds the store when it stops watching a worktree, which is part of the cleanup after a failed or cancelled lookup.
    private func holdCleanup(
        in store: WorkspaceFileContextStore,
        description: String
    ) async -> (started: XCTestExpectation, gate: CodemapGraphIndexGate) {
        let started = expectation(description: description)
        started.assertForOverFulfill = false
        let gate = await closedGate()
        await store.setWatcherServiceStateWillReconcileHandler { _, shouldWatch in
            guard !shouldWatch else { return }
            started.fulfill()
            await gate.pass()
        }
        return (started, gate)
    }

    /// Starts two lookups of one worktree. The gate holds the first one before it reads the worktree's files, or after
    /// that, when its watcher starts. The second one waits for the first.
    private func holdFirstOfTwoLookups(
        of cold: ColdWorktree,
        afterItsRootIsClaimed: Bool = false,
        secondBinding: AgentSessionWorktreeBinding? = nil,
        secondVisibleRoots: [WorkspaceRootRef]? = nil
    ) async -> HeldLookups {
        let firstIsHeld = expectation(description: "The first lookup is held")
        firstIsHeld.assertForOverFulfill = false
        let secondWaits = expectation(description: "The second lookup waits for the first")
        secondWaits.assertForOverFulfill = false
        let gate = await closedGate()
        let folderName = cold.worktree.lastPathComponent
        if afterItsRootIsClaimed {
            await cold.store.setWatcherPublisherIngressDidOpenHandler { _, _ in
                firstIsHeld.fulfill()
                await gate.pass()
            }
        } else {
            await cold.store.setRootLoadWillStartHandler { path in
                guard path.hasSuffix(folderName) else { return }
                firstIsHeld.fulfill()
                await gate.pass()
            }
        }
        let ownerID = cold.owner
        await cold.store.setSessionWorktreeLookupDidQueueHandler { owner, paths in
            if owner == ownerID, paths.contains(where: { $0.hasSuffix(folderName) }) {
                secondWaits.fulfill()
            }
        }
        let first = Task { await cold.lookUp() }
        await fulfillment(of: [firstIsHeld], timeout: 5)
        let second = Task { await cold.lookUp(secondBinding, visibleRoots: secondVisibleRoots) }
        await fulfillment(of: [secondWaits], timeout: 5)
        return HeldLookups(first: first, second: second, gate: gate)
    }

    private func results(
        of lookups: HeldLookups
    ) async throws -> (first: WorkspaceRootBindingProjection?, second: WorkspaceRootBindingProjection?) {
        try await (result(of: lookups.first), result(of: lookups.second))
    }

    /// Fails instead of waiting for a lookup that never ends.
    private func result(
        of lookup: Task<WorkspaceRootBindingProjection?, Never>
    ) async throws -> WorkspaceRootBindingProjection? {
        let ends = expectation(description: "The lookup ends")
        Task {
            _ = await lookup.value
            ends.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [ends], timeout: 10) == .completed else {
            XCTFail("A lookup didn't end")
            throw CancellationError()
        }
        return await lookup.value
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
