import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    /// Windows on a private runtime whose workspace storage is a temporary folder. Each helper
    /// registers its own cleanup, and teardown blocks run in reverse order, so a window closes
    /// before its runtime stops, and both before the storage setting is restored.
    @MainActor
    extension XCTestCase {
        /// Points workspace storage at a new temporary folder through the app's storage setting and
        /// returns the folder for the runtime's state. Workspace files go into its `Workspaces`
        /// folder. Call it before starting a runtime or opening a window.
        func makeDomainRuntimeStorage(name: String = #function) throws -> URL {
            let storage = try makeTestDirectory(name: name)
            let defaults = UserDefaults.standard
            let priorStoragePath = defaults.string(forKey: "GlobalCustomStorageURL")
            defaults.set(
                storage.appendingPathComponent("Workspaces", isDirectory: true).path,
                forKey: "GlobalCustomStorageURL"
            )
            addTeardownBlock {
                if let priorStoragePath {
                    defaults.set(priorStoragePath, forKey: "GlobalCustomStorageURL")
                } else {
                    defaults.removeObject(forKey: "GlobalCustomStorageURL")
                }
            }
            return storage
        }

        /// Starts a runtime on `storage` with its periodic file checks off. It notices a replaced file
        /// only when a window switches to that workspace.
        /// Starting another one on the same storage after a shutdown is a relaunch.
        func startDomainRuntime(on storage: URL) async throws -> MCPDomainRuntime {
            let runtime = MCPDomainRuntime(configuration: DomainRuntimeConfiguration(
                mode: .app,
                profileIdentifier: "domain-runtime-window-tests",
                storageDirectory: storage,
                eventDirectory: storage.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storage.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            addTeardownBlock {
                _ = await runtime.shutdown()
            }
            return runtime
        }

        /// Opens a window on `runtime`, registers it as the app does, and waits until its
        /// workspaces are initialized.
        func makeDomainRuntimeWindow(on runtime: MCPDomainRuntime) async -> WindowState {
            let window = MCPWindowTestSupport.makeWindowWithoutAutoStart(domainRuntime: runtime)
            WindowStatesManager.shared.registerWindowState(window)
            // The window list keeps an open window alive. A test can close it and watch it go.
            addTeardownBlock { @MainActor [weak window] in
                guard let window else { return }
                window.beginClose()
                await window.tearDown()
                await window.workspaceFilesViewModel.stopFileWatchers()
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            await window.workspaceManager.awaitInitialized()
            return window
        }

        /// A runtime client for a writer that isn't a test window, such as another window or a
        /// headless process. No test window has its ID, so each window projects its commits instead
        /// of skipping them as echoes of its own.
        func otherWriter(on runtime: MCPDomainRuntime) -> DomainWorkspaceAuthorityClient {
            DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1)
        }

        /// Creates `workspace` through the runtime, which writes its file and leaves its journal
        /// clean, and returns the file's location.
        func createSavedWorkspace(
            _ workspace: WorkspaceModel,
            in runtime: MCPDomainRuntime,
            storage: URL
        ) async throws -> URL {
            let fileURL = storage
                .appendingPathComponent("Workspaces", isDirectory: true)
                .appendingPathComponent(
                    DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id),
                    isDirectory: true
                )
                .appendingPathComponent("workspace.json")
            let outcome = try await otherWriter(on: runtime).create(workspace, fileURL: fileURL)
            XCTAssertEqual(outcome.disposition, .applied, "the creation of \(workspace.name)")
            return fileURL
        }

        func savedWorkspace(at fileURL: URL) throws -> WorkspaceModel {
            try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: Data(contentsOf: fileURL),
                fileURL: fileURL
            )
        }

        func runtimeWorkspace(
            _ workspaceID: UUID,
            in runtime: MCPDomainRuntime
        ) async throws -> (model: WorkspaceModel, snapshot: DomainWorkspaceSnapshot) {
            let answer = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let snapshot = try XCTUnwrap(answer, "the runtime's document")
            let model = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: snapshot.document.documentBytes,
                fileURL: snapshot.document.fileURL
            )
            return (model, snapshot)
        }

        /// Commits `change` to the runtime's current document as a working document only, as
        /// another window's capture does before its save.
        func commitWorkingDocument(
            of workspaceID: UUID,
            in runtime: MCPDomainRuntime,
            _ change: (inout WorkspaceModel) -> Void
        ) async throws {
            let current = try await runtimeWorkspace(workspaceID, in: runtime)
            var working = current.model
            change(&working)
            let outcome = try await otherWriter(on: runtime).replaceWorking(
                working,
                fileURL: current.snapshot.document.fileURL,
                expectedWorkspaceRevision: current.snapshot.revisions.workingRevision
            )
            XCTAssertEqual(outcome.disposition, .applied, "the working commit")
        }

        /// Saves until nothing is left to save. A single save can give up, because typing moves the
        /// version twice more after a moment and a save retries only once.
        func waitForACleanVersion(_ manager: WorkspaceManagerViewModel, workspaceID: UUID? = nil) async throws {
            let isClean = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                if case .notRequired = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID) {
                    true
                } else {
                    false
                }
            }
            guard isClean else {
                throw MCPWindowTestSupport.FixtureError.readinessFailed("timed out waiting for a save with nothing left to do")
            }
        }

        func switchWindow(
            _ window: WindowState,
            to workspaceID: UUID,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let manager = window.workspaceManager
            _ = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) { manager.workspace(withID: workspaceID) != nil }
            let target = try XCTUnwrap(manager.workspace(withID: workspaceID), "the window doesn't list the workspace")
            let result = await manager.requestWorkspaceSwitch(to: target, reason: "test")
            XCTAssertEqual(result, .switched, file: file, line: line)
        }
    }

    /// Reports one session that needs confirmation, so a manual switch waits at its dialog.
    @MainActor
    final class ConfirmationRequiringSwitchSessionProvider: WorkspaceSwitchSessionProvider {
        func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
            [WorkspaceSwitchSessionItem(
                id: "admission-test",
                count: 1,
                singularLabel: "test session",
                pluralLabel: "test sessions"
            )]
        }

        func cancelSwitchSessions() async {}
    }
#endif
