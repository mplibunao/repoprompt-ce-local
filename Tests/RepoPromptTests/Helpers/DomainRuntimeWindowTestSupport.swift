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

        /// Starts a runtime on `storage` with its file checks off. It never notices a replaced file.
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
            addTeardownBlock { @MainActor in
                window.beginClose()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            await window.workspaceManager.awaitInitialized()
            return window
        }
    }
#endif
