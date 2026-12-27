@testable import RepoPromptApp

@MainActor
extension WorkspaceFilesViewModel {
    /// Unloads every folder of a test's window, also the worktrees of its Agent sessions, and with them
    /// their file watchers. Closing a window leaves them running until the test process ends, and one
    /// process can only start 512.
    func stopFileWatchers() async {
        await unloadAllRootFolders()
        let store = workspaceFileContextStore
        await store.unloadRoots(ids: store.roots().map(\.id))
    }
}
