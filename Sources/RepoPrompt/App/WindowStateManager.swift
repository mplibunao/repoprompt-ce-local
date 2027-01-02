//
//  WindowStateManager.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-03-24.
//

import AppKit
import Combine
import Foundation
import KeyboardShortcuts
import Logging
import SwiftUI

private let windowRestoreLog = Logger(label: "com.repoprompt.app.window-restore")

struct WindowSessionSnapshot: Codable {
    var version: Int
    var windows: [WindowSessionEntry]
}

struct WindowSessionEntry: Codable {
    var windowKind: WindowKind
    var workspaceID: UUID?
    var workspaceName: String?
    var isSystemWorkspace: Bool
    var isEphemeral: Bool
    var primaryRepoPath: String?
    var lastFocused: Bool
    /// Sticky instance number for this workspace in this window (for deterministic restore)
    var workspaceInstanceNumber: Int?
}

struct WindowSessionCaptureCandidate {
    let windowID: Int
    let entry: WindowSessionEntry?
}

struct WindowInitialRefreshDeferral: Equatable {
    let id: UUID
    let waiterID: UUID
}

enum WindowSessionSnapshotBuilder {
    static func build(
        version: Int,
        candidates: [WindowSessionCaptureCandidate],
        excludedWindowIDs: Set<Int>
    ) -> WindowSessionSnapshot {
        var entries: [WindowSessionEntry] = []
        for candidate in candidates {
            guard !excludedWindowIDs.contains(candidate.windowID), let entry = candidate.entry else { continue }
            entries.append(entry)
        }
        return WindowSessionSnapshot(version: version, windows: entries)
    }
}

/// Holds back `windowSessions.json` writes while the saved session is loading from disk and
/// while any window's restore attempt runs.
///
/// After a crash, the last saved snapshot is the only record of the user's session. Early-launch
/// persistence requests (window registration, focus changes, initial workspace activation) would
/// otherwise capture the transient Default state and overwrite that snapshot before restore runs,
/// losing the session and with it the workspace whose Agent and Oracle settings the user expects
/// back. A window that took a restore entry shows Default until its restore attempt returns, so
/// capturing it then would write Default over its saved workspace. Requests that arrive in either
/// interval are deferred and flushed once restore is idle. Entries that no window has taken yet
/// don't hold the gate: every capture writes them back.
struct WindowSessionRestorePersistenceGate {
    private(set) var isRestoreSessionLoadPending = false
    private(set) var restoringWindowIDs: Set<Int> = []
    private(set) var deferredPersistReason: String?

    var isRestoreInProgress: Bool {
        isRestoreSessionLoadPending || !restoringWindowIDs.isEmpty
    }

    mutating func beginRestoreSessionLoad() {
        isRestoreSessionLoadPending = true
    }

    mutating func finishRestoreSessionLoad() {
        isRestoreSessionLoadPending = false
    }

    mutating func beginRestoringWindow(_ windowID: Int) {
        restoringWindowIDs.insert(windowID)
    }

    mutating func finishRestoringWindow(_ windowID: Int) {
        restoringWindowIDs.remove(windowID)
    }

    /// Returns true when a persist may proceed immediately. Otherwise the request
    /// is recorded (latest reason wins) so it can be flushed after restore.
    mutating func shouldPersistNow(reason: String) -> Bool {
        guard isRestoreInProgress else { return true }
        deferredPersistReason = reason
        return false
    }

    /// Returns the deferred persist reason exactly once, and only when restore is idle.
    mutating func takeFlushableDeferredReason() -> String? {
        guard !isRestoreInProgress, let reason = deferredPersistReason else { return nil }
        deferredPersistReason = nil
        return reason
    }
}

enum WindowSessionStore {
    static func sessionFileURL() -> URL {
        let base = MCPFilesystemConstants.identity.applicationSupportRootURL()
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("windowSessions.json")
    }
}

actor WindowSessionDiskWriter {
    private let fileURL: URL
    private var pendingTask: Task<Void, Never>?
    private var writeGeneration: UInt64 = 0

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func scheduleWrite(_ snapshot: WindowSessionSnapshot) {
        pendingTask?.cancel()
        writeGeneration += 1
        let generation = writeGeneration
        pendingTask = Task { [self, snapshot, generation] in
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await performScheduledWrite(snapshot, generation: generation)
        }
    }

    func writeImmediately(_ snapshot: WindowSessionSnapshot) {
        pendingTask?.cancel()
        pendingTask = nil
        writeGeneration += 1
        writeToDisk(snapshot)
    }

    private func performScheduledWrite(_ snapshot: WindowSessionSnapshot, generation: UInt64) {
        guard generation == writeGeneration else { return }
        pendingTask = nil
        writeToDisk(snapshot)
    }

    private func writeToDisk(_ snapshot: WindowSessionSnapshot) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        do {
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to write window session snapshot: \(error)")
        }
    }

    func load() -> WindowSessionSnapshot? {
        #if DEBUG
            let startMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            let snapshot = try decoder.decode(WindowSessionSnapshot.self, from: data)
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=success entries=\(snapshot.windows.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                    )
                }
            #endif
            return snapshot
        } catch {
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=missingOrFailed duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path) error=\(String(describing: error))"
                    )
                }
            #endif
            return nil
        }
    }
}

@MainActor
final class WorkspaceActivityCoordinator {
    struct ActivationLease: Equatable {
        fileprivate let id: UUID
        fileprivate let workspaceID: UUID
    }

    struct DeletionLease: Equatable {
        fileprivate let id: UUID
        let workspaceIDs: Set<UUID>
    }

    struct DeletionClaim: Equatable {
        let lease: DeletionLease
        let blockedReasonsByWorkspaceID: [UUID: String]
    }

    private final class WeakWorkspaceManager {
        weak var value: WorkspaceManagerViewModel?

        init(_ value: WorkspaceManagerViewModel) {
            self.value = value
        }
    }

    private var workspaceManagersByOwnerID: [UUID: WeakWorkspaceManager] = [:]
    private var activationWorkspaceIDByLeaseID: [UUID: UUID] = [:]
    private var deletionLeaseIDByWorkspaceID: [UUID: UUID] = [:]

    func register(ownerID: UUID, workspaceManager: WorkspaceManagerViewModel) {
        workspaceManagersByOwnerID[ownerID] = WeakWorkspaceManager(workspaceManager)
    }

    func unregister(ownerID: UUID) {
        workspaceManagersByOwnerID.removeValue(forKey: ownerID)
    }

    func beginActivation(workspaceID: UUID) -> ActivationLease? {
        guard deletionLeaseIDByWorkspaceID[workspaceID] == nil else { return nil }
        let lease = ActivationLease(id: UUID(), workspaceID: workspaceID)
        activationWorkspaceIDByLeaseID[lease.id] = workspaceID
        return lease
    }

    func endActivation(_ lease: ActivationLease) {
        guard activationWorkspaceIDByLeaseID[lease.id] == lease.workspaceID else { return }
        activationWorkspaceIDByLeaseID.removeValue(forKey: lease.id)
    }

    func claimDeletion(workspaceIDs: Set<UUID>) -> DeletionClaim {
        pruneReleasedWorkspaceManagers()
        let activeWorkspaceIDs = Set(workspaceManagersByOwnerID.values.compactMap {
            $0.value?.activeWorkspaceID
        })
        let activatingWorkspaceIDs = Set(activationWorkspaceIDByLeaseID.values)
        let leaseID = UUID()
        var claimedWorkspaceIDs = Set<UUID>()
        var blockedReasonsByWorkspaceID: [UUID: String] = [:]

        for workspaceID in workspaceIDs {
            if activeWorkspaceIDs.contains(workspaceID) {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace is active in an open window."
            } else if activatingWorkspaceIDs.contains(workspaceID) {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace is being activated in another window."
            } else if deletionLeaseIDByWorkspaceID[workspaceID] != nil {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace deletion is already in progress."
            } else {
                deletionLeaseIDByWorkspaceID[workspaceID] = leaseID
                claimedWorkspaceIDs.insert(workspaceID)
            }
        }

        return DeletionClaim(
            lease: DeletionLease(id: leaseID, workspaceIDs: claimedWorkspaceIDs),
            blockedReasonsByWorkspaceID: blockedReasonsByWorkspaceID
        )
    }

    func releaseDeletion(_ lease: DeletionLease) {
        for workspaceID in lease.workspaceIDs where deletionLeaseIDByWorkspaceID[workspaceID] == lease.id {
            deletionLeaseIDByWorkspaceID.removeValue(forKey: workspaceID)
        }
    }

    private func pruneReleasedWorkspaceManagers() {
        workspaceManagersByOwnerID = workspaceManagersByOwnerID.filter { $0.value.value != nil }
    }
}

/// Manages all the open WindowState objects, letting you easily
/// find the "latest" one or broadcast to all windows if needed.
@MainActor
class WindowStatesManager: ObservableObject {
    private final class WeakWindowState {
        weak var value: WindowState?

        init(_ value: WindowState) {
            self.value = value
        }
    }

    /// 🚀 Single, shared instance for the entire app
    static let shared = WindowStatesManager()

    /// Serializes workspace activation and deletion claims across every app window.
    let workspaceActivityCoordinator = WorkspaceActivityCoordinator()

    /// Flag indicating the app is terminating. When true, observation-triggering
    /// operations should be skipped to prevent EXC_BAD_ACCESS crashes during shutdown.
    /// This is checked by views and view models before triggering updates.
    private(set) var isTerminating = false

    /// When the quit stops waiting for saves, set once it starts to. No save starts after it.
    var saveDeadline: ContinuousClock.Instant?

    var isPastSaveDeadline: Bool {
        saveDeadline.map { $0 <= .now } ?? false
    }

    /// Prevent accidental secondary instances
    private init() {
        autoRestoreWorkspacesEnabled = UserDefaults.standard.object(forKey: WindowStatesManager.autoRestoreDefaultsKey) as? Bool ?? false
        GlobalSettingsStore.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.isTerminating else { return }
                updateKeyboardShortcutsState()
            }
            .store(in: &focusCancellables)
        updateKeyboardShortcutsState()
    }

    // ──────────────────────────────────────────────────────────────
    // Existing stored properties follow (unchanged)
    // ──────────────────────────────────────────────────────────────

    /// All active windows in the order they were created
    @Published var allWindows: [WindowState] = []

    /// Any incoming URLs that arrived before a window was ready
    @Published var pendingURLs: [URL] = []
    @Published var autoRestoreWorkspacesEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(autoRestoreWorkspacesEnabled, forKey: WindowStatesManager.autoRestoreDefaultsKey)
        }
    }

    /// We keep references to the focus-change cancellables (if we needed direct Combine usage),
    /// but in this example we rely on a callback approach from each WindowState.
    private var focusCancellables = Set<AnyCancellable>()

    private static let autoRestoreDefaultsKey = "autoRestoreWorkspacesEnabled_v2"

    /// Promotes the Pro default for auto-restore only when the user has never
    /// explicitly picked a value for this setting.
    static func applyProAutoRestoreDefaultIfUnset() {
        guard UserDefaults.standard.object(forKey: autoRestoreDefaultsKey) == nil else { return }
        shared.autoRestoreWorkspacesEnabled = true
    }

    /// Monotonically-increasing "next instance number" per workspace ID.
    /// This value only ever increases within the app lifetime; we do not reuse numbers.
    private var nextInstanceNumberByWorkspace: [UUID: Int] = [:]

    /// Current assigned instance number per window ID.
    /// Tuple stores the workspace ID and the assigned instance number for that window.
    private var assignedInstanceByWindowID: [Int: (workspaceID: UUID, number: Int)] = [:]

    /// Remembers a window's previously assigned number per workspace
    /// to support reclaiming the same number when it returns.
    private var windowWorkspaceNumberHistory: [Int: [UUID: Int]] = [:]

    /// Restored instance numbers available for each workspace from the last session.
    /// Numbers are consumed as windows for that workspace are restored.
    private var restoredInstanceNumbersByWorkspace: [UUID: [Int]] = [:]

    /// Waiters for programmatic window creation.
    /// Each waiter is waiting for a new window to be registered that wasn't in the excluded set.
    private struct WindowOpenWaiter {
        let id: UUID
        let excludeWindowIDs: Set<Int>
        let expectedInitialRefreshDeferralID: UUID?
        /// True only for the launch restore driver's request: the window that satisfies it takes
        /// the next saved entry. Windows opened for any other caller serve that caller.
        let takesLaunchRestoreEntry: Bool
        let continuation: CheckedContinuation<WindowState, Error>

        var defersInitialAgentSystemWorkspaceRefresh: Bool {
            expectedInitialRefreshDeferralID != nil
        }
    }

    private var windowOpenWaiters: [WindowOpenWaiter] = []
    private var pendingInitialRefreshDeferrals: [WindowInitialRefreshDeferral] = []

    private let windowSessionWriter = WindowSessionDiskWriter(
        fileURL: WindowSessionStore.sessionFileURL()
    )
    private var explicitlyClosingWindowIDs: Set<Int> = []
    /// A closing window may leave `allWindows` before app termination starts. Weak retention
    /// lets termination join any still-live teardown without extending the window's lifetime.
    private var closingWindowReferences: [WeakWindowState] = []
    // AppKit can unregister and release windows before the asynchronous termination task starts.
    // Capture participants at the synchronous termination fence so their process owners survive
    // until Context Builder and Agent Mode teardown have both joined.
    private var terminationWindowSnapshot: [WindowState] = []
    private var restoreQueue: [WindowSessionEntry] = []
    private var hasLoadedRestoreSession = false
    private var restorePersistenceGate = WindowSessionRestorePersistenceGate()
    /// Windows opened for an `openNewMainWindow` caller other than the launch restore driver.
    /// The session load doesn't hand them saved entries, because they serve that caller.
    private var windowIDsOpenedForCallers: Set<Int> = []
    /// Set when the launch restore driver requests its first window. From then on, a window that
    /// registers without the driver's request takes no saved entry.
    private var launchRestoreDriverStarted = false
    /// True from the driver's window request until a window satisfies it.
    private var launchRestoreOpenInFlight = false
    #if DEBUG
        private var launchRestoreDoneLogged = false
    #endif
    /// The window the user was in when the driver requested a window while the app was active.
    /// The driver's window hands key focus back to it.
    private weak var launchRestoreFocusReturnWindow: WindowState?
    /// The saved workspace each restoring window is restoring. A window's own restore fields
    /// can't answer this: its pending entry clears when the restore task starts, and its
    /// unresolved entry clears when any real workspace becomes active.
    private var restoringEntryWorkspaceIDByWindowID: [Int: UUID] = [:]

    func claimInitialRefreshDeferralForNewWindow() -> WindowInitialRefreshDeferral? {
        guard !pendingInitialRefreshDeferrals.isEmpty else { return nil }
        return pendingInitialRefreshDeferrals.removeFirst()
    }

    private func clearPendingInitialRefreshDeferral(waiterID: UUID) {
        pendingInitialRefreshDeferrals.removeAll { $0.waiterID == waiterID }
    }

    nonisolated static func initialAgentSystemWorkspaceRefreshDeferralClaimMatches(
        waiterID: UUID,
        expectedDeferralID: UUID?,
        claimedWaiterID: UUID?,
        claimedDeferralID: UUID?
    ) -> Bool {
        guard let expectedDeferralID else { return true }
        return claimedWaiterID == waiterID && claimedDeferralID == expectedDeferralID
    }

    /// Returns the *most recently added* window if it exists
    var latestWindowState: WindowState? {
        allWindows.last
    }

    /// Returns whether multi-window routing should be enforced (multiple windows are open).
    /// Use this for behavior/error messages, not for UI binding.
    var isMultiWindowModeEffectivelyActive: Bool {
        allWindows.count > 1
    }

    /// Finds a window that's showing a specific workspace
    func findWindowState(showing workspaceId: UUID) -> WindowState? {
        allWindows.first { $0.workspaceManager.activeWorkspace?.id == workspaceId }
    }

    /// Counts how many windows are showing a specific workspace
    func countWindowsShowing(workspaceId: UUID) -> Int {
        allWindows.count(where: { $0.workspaceManager.activeWorkspace?.id == workspaceId })
    }

    /// Windows outside `allWindows` whose weak references still resolve. A window leaves the open
    /// list before its teardown runs, so work it started can still be in progress.
    var closingWindows: [WindowState] {
        closingWindowReferences.compactMap(\.value)
    }

    /// True from app launch until the saved window session has loaded. A window that registers
    /// in this interval may still be handed a restore entry when the load finishes. After it,
    /// each loaded entry has gone to a registered window or waits for the next window to register.
    var isRestoreSessionLoadPending: Bool {
        restorePersistenceGate.isRestoreSessionLoadPending
    }

    /// True while a saved window for `workspaceID` is still to reopen: its entry waits in the
    /// restore queue, or a window is restoring it. Matches by saved workspace UUID only.
    func hasPendingLaunchRestore(workspaceID: UUID) -> Bool {
        restoreQueue.contains { $0.workspaceID == workspaceID }
            || restoringEntryWorkspaceIDByWindowID.values.contains(workspaceID)
    }

    func loadWindowRestoreSessionIfNeeded() {
        guard !hasLoadedRestoreSession else { return }
        hasLoadedRestoreSession = true
        guard autoRestoreWorkspacesEnabled else {
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.session skipped reason=autoRestoreDisabled registeredWindows=\(allWindows.count)")
            #endif
            return
        }

        #if DEBUG
            let loadStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        restorePersistenceGate.beginRestoreSessionLoad()
        Task { [weak self] in
            guard let self else { return }
            let snapshot = await windowSessionWriter.load()
            await MainActor.run {
                let entries = snapshot?.windows.filter { !$0.isEphemeral } ?? []
                #if DEBUG
                    if let loadStartMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.session loaded snapshotEntries=\(snapshot?.windows.count ?? 0) restoredEntries=\(entries.count) registeredWindows=\(self.allWindows.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: loadStartMS))"
                        )
                    }
                    let applyStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
                #endif

                // Seed instance-number state from snapshot for deterministic restore
                self.preseedInstanceNumberState(from: snapshot)

                self.installLoadedRestoreEntries(entries)
                #if DEBUG
                    if let applyStartMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.session applied restoredEntries=\(entries.count) registeredWindows=\(self.allWindows.count) remainingQueue=\(self.restoreQueue.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: applyStartMS))"
                        )
                    }
                #endif
            }
        }
    }

    private func installLoadedRestoreEntries(_ entries: [WindowSessionEntry]) {
        restoreQueue = entries
        restorePersistenceGate.finishRestoreSessionLoad()
        if !entries.isEmpty {
            applyRestoreEntriesIfPossible()
        }
        flushDeferredWindowSessionPersistIfRestoreIdle()
        advanceLaunchRestore()
    }

    /// Pre-seeds instance number state from a loaded session snapshot.
    /// This ensures that restored windows get the same instance numbers they had before.
    private func preseedInstanceNumberState(from snapshot: WindowSessionSnapshot?) {
        restoredInstanceNumbersByWorkspace.removeAll()
        nextInstanceNumberByWorkspace.removeAll()
        guard let snapshot else { return }

        var maxByWorkspace: [UUID: Int] = [:]
        for entry in snapshot.windows {
            guard !entry.isEphemeral, let workspaceID = entry.workspaceID else { continue }

            // Only process entries with valid instance numbers
            guard let number = entry.workspaceInstanceNumber, number >= 1 else { continue }

            restoredInstanceNumbersByWorkspace[workspaceID, default: []].append(number)
            maxByWorkspace[workspaceID] = max(maxByWorkspace[workspaceID] ?? number, number)
        }

        // Normalize lists (unique, sorted) for deterministic consumption order
        for (wsID, numbers) in restoredInstanceNumbersByWorkspace {
            let uniqueSorted = Array(Set(numbers)).sorted()
            restoredInstanceNumbersByWorkspace[wsID] = uniqueSorted
        }

        // Set "next" counters just past the highest restored instance
        for (wsID, maxNumber) in maxByWorkspace {
            nextInstanceNumberByWorkspace[wsID] = maxNumber + 1
        }
    }

    /// Finds a window that's showing a workspace containing a specific folder
    func findWindowState(forFolderPath path: String) -> WindowState? {
        allWindows.first { ws in
            guard let activeWS = ws.workspaceManager.activeWorkspace else { return false }
            return activeWS.repoPaths.contains { repoPath in
                let expanded = (repoPath as NSString).expandingTildeInPath
                return expanded == (path as NSString).expandingTildeInPath
            }
        }
    }

    // MARK: - Programmatic Window Creation

    /// Opens a new main window and waits for it to be registered.
    ///
    /// This method uses `AppWindowOpener` to trigger SwiftUI's `openWindow(id: "main")`,
    /// then waits for the new window to appear in `allWindows`.
    ///
    /// - Returns: The newly created `WindowState`
    /// - Throws: `WindowOpenError.openerUnavailable` if no opener is installed
    func openNewMainWindow(
        deferringInitialAgentSystemWorkspaceRefresh: Bool = false,
        takingLaunchRestoreEntry: Bool = false
    ) async throws -> WindowState {
        // Capture existing window IDs to identify the new one
        let excludeWindowIDs = Set(allWindows.map(\.windowID))
        let waiterID = UUID()
        let refreshDeferral = deferringInitialAgentSystemWorkspaceRefresh
            ? WindowInitialRefreshDeferral(id: UUID(), waiterID: waiterID)
            : nil
        if let refreshDeferral {
            pendingInitialRefreshDeferrals.append(refreshDeferral)
        }

        // Wait for the new window to be registered
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Add waiter
                windowOpenWaiters.append(WindowOpenWaiter(
                    id: waiterID,
                    excludeWindowIDs: excludeWindowIDs,
                    expectedInitialRefreshDeferralID: refreshDeferral?.id,
                    takesLaunchRestoreEntry: takingLaunchRestoreEntry,
                    continuation: continuation
                ))

                // Trigger window creation via SwiftUI
                do {
                    try AppWindowOpener.shared.openMainWindow()
                } catch {
                    self.cancelWindowOpenWaiter(id: waiterID, error: error)
                    return
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelWindowOpenWaiter(id: waiterID, error: CancellationError())
            }
        }
    }

    private func cancelWindowOpenWaiter(id waiterID: UUID, error: Error) {
        guard let index = windowOpenWaiters.firstIndex(where: { $0.id == waiterID }) else {
            // If the waiter is already gone, it may have been fulfilled and resumed; do not clear a
            // routed window's claimed deferral from a late cancellation handler.
            clearPendingInitialRefreshDeferral(waiterID: waiterID)
            return
        }
        let waiter = windowOpenWaiters.remove(at: index)
        if waiter.defersInitialAgentSystemWorkspaceRefresh {
            cleanupInitialRefreshDeferral(waiterID: waiter.id, reason: "waiterCancelled")
        }
        waiter.continuation.resume(throwing: error)
    }

    private func cleanupInitialRefreshDeferral(waiterID: UUID, reason: String) {
        clearPendingInitialRefreshDeferral(waiterID: waiterID)
        let claimedWindows = allWindows.filter { $0.claimedInitialRefreshDeferralWaiterID == waiterID }
        for window in claimedWindows {
            #if DEBUG
                WorkspaceRestorePerfLog.log(
                    "agentSessionIndex.initialSystemRefreshDeferral cleanup windowID=\(window.windowID) waiterID=\(waiterID.uuidString.prefix(8)) deferralID=\(window.claimedInitialRefreshDeferralID?.uuidString.prefix(8).description ?? "nil") reason=\(reason)"
                )
            #endif
            window.agentModeViewModel.finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: true)
        }
    }

    // MARK: - Programmatic Window Close

    func requestCloseWindow(windowID: Int, authorization: WindowCloseAuthorization? = nil) throws {
        guard let state = allWindows.first(where: { $0.windowID == windowID }) else {
            throw NSError(
                domain: "WindowStatesManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown window_id \(windowID)"]
            )
        }
        state.requestClose(authorization: authorization)
    }

    /// Removes and returns the waiter a newly registered window satisfies. The caller resumes it
    /// once the window's restore entry is decided.
    private func takeWindowOpenWaiter(for newState: WindowState) -> WindowOpenWaiter? {
        guard let index = windowOpenWaiterIndex(for: newState) else { return nil }

        let waiter = windowOpenWaiters.remove(at: index)
        if waiter.defersInitialAgentSystemWorkspaceRefresh {
            verifyInitialRefreshDeferralClaim(waiter: waiter, newState: newState)
        }
        return waiter
    }

    private func windowOpenWaiterIndex(for newState: WindowState) -> Int? {
        if let claimedWaiterID = newState.claimedInitialRefreshDeferralWaiterID,
           let claimedDeferralID = newState.claimedInitialRefreshDeferralID
        {
            if let claimedWaiterIndex = windowOpenWaiters.firstIndex(where: { waiter in
                waiter.id == claimedWaiterID
                    && waiter.expectedInitialRefreshDeferralID == claimedDeferralID
                    && !waiter.excludeWindowIDs.contains(newState.windowID)
            }) {
                return claimedWaiterIndex
            }

            cleanupClaimedInitialRefreshDeferral(
                for: newState,
                reason: "noMatchingClaimedWindowOpenWaiter"
            )
            return windowOpenWaiters.firstIndex(where: { waiter in
                !waiter.defersInitialAgentSystemWorkspaceRefresh
                    && !waiter.excludeWindowIDs.contains(newState.windowID)
            })
        }

        return windowOpenWaiters.firstIndex(where: { waiter in
            !waiter.defersInitialAgentSystemWorkspaceRefresh
                && !waiter.excludeWindowIDs.contains(newState.windowID)
        })
    }

    private func verifyInitialRefreshDeferralClaim(waiter: WindowOpenWaiter, newState: WindowState) {
        clearPendingInitialRefreshDeferral(waiterID: waiter.id)
        let matches = Self.initialAgentSystemWorkspaceRefreshDeferralClaimMatches(
            waiterID: waiter.id,
            expectedDeferralID: waiter.expectedInitialRefreshDeferralID,
            claimedWaiterID: newState.claimedInitialRefreshDeferralWaiterID,
            claimedDeferralID: newState.claimedInitialRefreshDeferralID
        )
        guard !matches else { return }

        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "agentSessionIndex.initialSystemRefreshDeferral attributionMismatch routedWindowID=\(newState.windowID) waiterID=\(waiter.id.uuidString.prefix(8)) expectedDeferralID=\(waiter.expectedInitialRefreshDeferralID?.uuidString.prefix(8).description ?? "nil") claimedWaiterID=\(newState.claimedInitialRefreshDeferralWaiterID?.uuidString.prefix(8).description ?? "nil") claimedDeferralID=\(newState.claimedInitialRefreshDeferralID?.uuidString.prefix(8).description ?? "nil")"
            )
            assertionFailure("Programmatic new-window Agent refresh deferral was claimed by a different window than the routed waiter.")
        #endif

        for window in allWindows where window !== newState && window.claimedInitialRefreshDeferralWaiterID == waiter.id {
            window.agentModeViewModel.finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: true)
        }
    }

    private func cleanupClaimedInitialRefreshDeferral(for state: WindowState, reason: String) {
        guard let waiterID = state.claimedInitialRefreshDeferralWaiterID else { return }
        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "agentSessionIndex.initialSystemRefreshDeferral unmatchedClaim windowID=\(state.windowID) waiterID=\(waiterID.uuidString.prefix(8)) deferralID=\(state.claimedInitialRefreshDeferralID?.uuidString.prefix(8).description ?? "nil") reason=\(reason)"
            )
        #endif
        state.agentModeViewModel.finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: true)
    }

    private func applyNextRestoreEntryIfAvailable(to state: WindowState) {
        guard !restoreQueue.isEmpty else { return }
        let entry = restoreQueue.removeFirst()
        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "restore.entry assign windowID=\(state.windowID) workspaceID=\(WorkspaceRestorePerfLog.shortID(entry.workspaceID)) workspaceName=\(entry.workspaceName ?? "nil") isSystem=\(entry.isSystemWorkspace) remainingQueue=\(restoreQueue.count) registeredWindows=\(allWindows.count)"
            )
        #endif
        let windowID = state.windowID
        restorePersistenceGate.beginRestoringWindow(windowID)
        restoringEntryWorkspaceIDByWindowID[windowID] = entry.workspaceID
        state.applyWindowRestoreEntry(entry) { [weak self] in
            guard let self else { return }
            restoringEntryWorkspaceIDByWindowID.removeValue(forKey: windowID)
            restorePersistenceGate.finishRestoringWindow(windowID)
            flushDeferredWindowSessionPersistIfRestoreIdle()
            advanceLaunchRestore()
        }
    }

    /// Attempt to apply restore entries to any already-registered windows.
    private func applyRestoreEntriesIfPossible() {
        guard !restoreQueue.isEmpty else { return }
        for state in allWindows where !restoreQueue.isEmpty && !windowIDsOpenedForCallers.contains(state.windowID) {
            applyNextRestoreEntryIfAvailable(to: state)
        }
    }

    /// Decides whether a window takes a saved entry. This runs in the turn that adds the window to
    /// `allWindows`, before MCP can see the window, so a window that takes an entry already reports
    /// its restore in flight to the first MCP request that reaches it.
    private func assignLaunchRestoreEntry(to state: WindowState, openWaiter: WindowOpenWaiter?) {
        if let openWaiter {
            guard openWaiter.takesLaunchRestoreEntry else {
                windowIDsOpenedForCallers.insert(state.windowID)
                logRegisteredWithoutEntry(state, reason: "openedForCaller")
                return
            }
            launchRestoreOpenInFlight = false
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.driver openRegistered windowID=\(state.windowID)")
            #endif
            applyNextRestoreEntryIfAvailable(to: state)
            installLaunchRestoreFocusReturn(on: state)
            return
        }
        // Windows macOS reopens, the first scene, and any window opened before the driver starts
        // take entries in saved order. After the driver starts, an unrequested window (a Dock or
        // File > New Window) stays a plain window so it can't take the entry the driver opened a
        // window for.
        guard !launchRestoreDriverStarted else {
            logRegisteredWithoutEntry(state, reason: "registeredAfterDriverStarted")
            return
        }
        applyNextRestoreEntryIfAvailable(to: state)
    }

    private func logRegisteredWithoutEntry(_ state: WindowState, reason: String) {
        #if DEBUG
            guard !restoreQueue.isEmpty || isRestoreSessionLoadPending else { return }
            WorkspaceRestorePerfLog.log(
                "restore.window registeredWithoutEntry windowID=\(state.windowID) reason=\(reason)"
            )
        #endif
    }

    // MARK: - Launch Restore Driver

    /// Opens a window for the next saved entry that no window took. It opens one window at a time,
    /// and only after every restore attempt that started earlier has returned, so the first
    /// window's restore runs without competition and driver-opened windows never restore
    /// concurrently. Called when the session file finishes loading, when a restore attempt
    /// returns, and when a restoring window closes.
    private func advanceLaunchRestore() {
        guard !isTerminating, !launchRestoreOpenInFlight, restorePersistenceGate.restoringWindowIDs.isEmpty else { return }
        guard !restoreQueue.isEmpty else {
            #if DEBUG
                if launchRestoreDriverStarted, !launchRestoreDoneLogged {
                    launchRestoreDoneLogged = true
                    WorkspaceRestorePerfLog.log("restore.driver done")
                }
            #endif
            return
        }
        // With no window registered yet, the first window takes the next entry when it registers.
        guard !allWindows.isEmpty, AppWindowOpener.shared.isAvailable else { return }

        launchRestoreDriverStarted = true
        launchRestoreOpenInFlight = true
        launchRestoreFocusReturnWindow = NSApplication.shared.isActive ? windowInUse() : nil
        #if DEBUG
            WorkspaceRestorePerfLog.log("restore.driver openRequested remaining=\(restoreQueue.count)")
        #endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !isTerminating else {
                launchRestoreOpenInFlight = false
                return
            }
            do {
                _ = try await openNewMainWindow(takingLaunchRestoreEntry: true)
            } catch {
                // The driver stops for the rest of this run: it opens a window only when no restore
                // is running, so no restore event is left to call it again. The entries stay in the
                // session file and reopen at the next launch, and routing refuses their workspaces
                // until then.
                launchRestoreOpenInFlight = false
                launchRestoreFocusReturnWindow = nil
                windowRestoreLog.warning(
                    "Launch restore could not open a window for a saved entry (\(error.localizedDescription)). The \(restoreQueue.count) saved windows that haven't reopened stay in the session file and reopen at the next launch."
                )
                #if DEBUG
                    WorkspaceRestorePerfLog.log("restore.driver openFailed error=\(String(describing: error))")
                #endif
            }
        }
    }

    /// The registered window that is key, or else main, at the moment of the call.
    private func windowInUse() -> WindowState? {
        if let keyWindow = NSApplication.shared.keyWindow,
           let state = allWindows.first(where: { $0.nsWindow === keyWindow })
        {
            return state
        }
        if let mainWindow = NSApplication.shared.mainWindow {
            return allWindows.first { $0.nsWindow === mainWindow }
        }
        return nil
    }

    /// Makes the window the user was in key again if opening the driver's window made that window
    /// key, so a restored window opens behind the one in use.
    private func installLaunchRestoreFocusReturn(on state: WindowState) {
        guard let target = launchRestoreFocusReturnWindow else { return }
        launchRestoreFocusReturnWindow = nil
        state.onAttachedAsKey = { [weak self, weak target] in
            guard let self, let target, !target.isClosing,
                  allWindows.contains(where: { $0 === target })
            else { return }
            target.nsWindow?.makeKeyAndOrderFront(nil)
        }
        state.resolveAttachedAsKeyHook()
    }

    func registerWindowState(_ state: WindowState) {
        guard !isTerminating else {
            state.beginClose()
            return
        }
        closingWindowReferences.removeAll { $0.value == nil || $0.value === state }
        // Prevent duplicate registration
        guard !allWindows.contains(where: { $0 === state }) else { return }

        #if DEBUG
            let registerStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        allWindows.append(state)
        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "restore.window registered windowID=\(state.windowID) registeredWindows=\(allWindows.count) pendingRestoreEntries=\(restoreQueue.count)"
            )
        #endif

        // Notify that window count changed
        NotificationCenter.default.post(name: .windowCountDidChange, object: nil)

        // The waiter for programmatic window creation, if this window satisfies one
        let openWaiter = takeWindowOpenWaiter(for: state)

        // Listen for focus changes in the window state:
        state.onFocusChanged = { [weak self] isFocused in
            guard let self else { return }
            updateKeyboardShortcutsState()
            persistWindowSession(reason: "focusChanged:\(isFocused)")
        }

        // Hook into workspace switches for this window and assign a sticky instance number
        state.workspaceManager.addWorkspaceDidSwitchListener(label: "windowStateManager") { [weak self, weak state] newWorkspace in
            guard let self, let state else { return }
            let number = recordWorkspaceSwitch(forWindowID: state.windowID, to: newWorkspace)
            // Publish to the window so UI can react (e.g., in the title)
            state.workspaceInstanceNumber = number
            state.requestWindowTitleUpdate(reason: .workspaceChanged)
            persistWindowSession(reason: "workspaceSwitch")
        }

        assignLaunchRestoreEntry(to: state, openWaiter: openWaiter)
        openWaiter?.continuation.resume(returning: state)

        // Assign an initial instance number if the workspace is already set
        if let ws = state.workspaceManager.activeWorkspace {
            let n = recordWorkspaceSwitch(forWindowID: state.windowID, to: ws)
            state.workspaceInstanceNumber = n
            state.requestWindowTitleUpdate(reason: .workspaceChanged)
        }

        // If we have pending URLs that arrived *before* any windows,
        // route them through the app router so scoped routes are parsed before
        // choosing a target window. Drain once and preserve ordering.
        let urlsToRoute = pendingURLs
        pendingURLs.removeAll()
        if !urlsToRoute.isEmpty {
            Task { @MainActor in
                for url in urlsToRoute {
                    await AppDeepLinkRouter.shared.route(url: url, preferredLegacyWindow: state)
                }
            }
        }

        updateKeyboardShortcutsState()
        persistWindowSession(reason: "registerWindow")
        #if DEBUG
            if let registerStartMS {
                WorkspaceRestorePerfLog.log(
                    "restore.window registerComplete windowID=\(state.windowID) registeredWindows=\(allWindows.count) remainingRestoreEntries=\(restoreQueue.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: registerStartMS))"
                )
            }
        #endif
    }

    func unregisterWindowState(_ state: WindowState) {
        state.beginClose()
        if let idx = allWindows.firstIndex(where: { $0 === state }) {
            allWindows.remove(at: idx)
            closingWindowReferences.removeAll { $0.value == nil || $0.value === state }
            closingWindowReferences.append(WeakWindowState(state))
        }
        explicitlyClosingWindowIDs.remove(state.windowID)
        windowIDsOpenedForCallers.remove(state.windowID)
        // A window that closes mid-restore must not leave the persistence gate held.
        let wasRestoring = restorePersistenceGate.restoringWindowIDs.contains(state.windowID)
        restorePersistenceGate.finishRestoringWindow(state.windowID)
        restoringEntryWorkspaceIDByWindowID.removeValue(forKey: state.windowID)

        // Skip notifications and updates during termination to prevent observation crashes
        guard !isTerminating else { return }

        // Notify that window count changed
        NotificationCenter.default.post(name: .windowCountDidChange, object: nil)

        // Inform the network manager that this window is gone
        Task { await ServerNetworkManager.shared.clearWindowSelectionIfClosed(state.windowID) }

        // Then update shortcuts in case we lost a focused window
        updateKeyboardShortcutsState()

        // Clear instance assignment for this window without reusing numbers
        clearInstanceAssignment(forWindowID: state.windowID)

        // The closed window's restore task may still finish in the background; the next saved
        // window doesn't wait for it.
        if wasRestoring {
            advanceLaunchRestore()
        }

        Task { @MainActor in
            await self.persistWindowSessionImmediately(reason: "unregisterWindow:\(state.windowID)")
        }
    }

    func markWindowAsExplicitlyClosing(windowID: Int) {
        guard !isTerminating, allWindows.contains(where: { $0.windowID == windowID }), explicitlyClosingWindowIDs.insert(windowID).inserted else { return }

        Task { @MainActor in
            await self.persistWindowSessionImmediately(reason: "explicitClose:\(windowID)")
        }
    }

    func persistWindowSession(reason: String = "unspecified") {
        guard !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        guard restorePersistenceGate.shouldPersistNow(reason: reason) else {
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferred reason=\(reason)")
            #endif
            return
        }
        let snapshot = captureCurrentSession()
        Task { await windowSessionWriter.scheduleWrite(snapshot) }
    }

    func persistWindowSessionImmediately(reason: String = "unspecified") async {
        guard !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        guard restorePersistenceGate.shouldPersistNow(reason: reason) else {
            // Preserve the on-disk snapshot: it is still the authoritative record of
            // the previous session while restore has not finished applying it.
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferredImmediate reason=\(reason)")
            #endif
            return
        }
        let snapshot = captureCurrentSession()
        await windowSessionWriter.writeImmediately(snapshot)
    }

    private func flushDeferredWindowSessionPersistIfRestoreIdle() {
        guard let reason = restorePersistenceGate.takeFlushableDeferredReason() else { return }
        persistWindowSession(reason: "deferredDuringRestore:\(reason)")
    }

    /// Captures the registered windows, then every saved entry no window has taken yet, so a save
    /// made before the launch restore finishes keeps the windows still waiting to reopen.
    private func captureCurrentSession() -> WindowSessionSnapshot {
        let candidates = allWindows.map { window -> WindowSessionCaptureCandidate in
            guard let workspace = window.workspaceManager.activeWorkspace, !workspace.isEphemeral else {
                return WindowSessionCaptureCandidate(windowID: window.windowID, entry: nil)
            }
            // A window whose restore target could not be resolved sits on the system Default
            // workspace. Persisting that observed state would overwrite the snapshot with a
            // layout the user never chose, so re-emit the entry we failed to restore. Any
            // later switch to a real workspace clears the flag and captures normally.
            if let unresolved = window.unresolvedRestoreEntry, workspace.isSystemWorkspace {
                return WindowSessionCaptureCandidate(windowID: window.windowID, entry: unresolved)
            }

            let primaryPath = workspace.repoPaths.first.map { repoPath in
                (repoPath as NSString).expandingTildeInPath
            }

            let entry = WindowSessionEntry(
                windowKind: window.kind,
                workspaceID: workspace.id,
                workspaceName: workspace.name,
                isSystemWorkspace: workspace.isSystemWorkspace,
                isEphemeral: workspace.isEphemeral,
                primaryRepoPath: primaryPath,
                lastFocused: window.isCurrentlyFocused,
                workspaceInstanceNumber: window.workspaceInstanceNumber
            )
            return WindowSessionCaptureCandidate(windowID: window.windowID, entry: entry)
        }

        var snapshot = WindowSessionSnapshotBuilder.build(
            version: 4,
            candidates: candidates,
            excludedWindowIDs: explicitlyClosingWindowIDs
        )
        snapshot.windows.append(contentsOf: restoreQueue)
        return snapshot
    }

    // MARK: - Keyboard Shortcuts Enabling/Disabling

    /// Updates `KeyboardShortcuts.isEnabled` depending on whether
    /// any of our tracked windows is currently focused and if shortcuts are enabled in settings.
    private func updateKeyboardShortcutsState() {
        // Skip during termination to prevent observation crashes
        guard !isTerminating else { return }

        let shortcutsEnabled = GlobalSettingsStore.shared.enableKeyboardShortcuts()

        // If *any* window is currently focused AND shortcuts are enabled, enable shortcuts; otherwise disable them.
        let anyFocused = allWindows.contains { $0.isCurrentlyFocused == true }
        let shouldEnable = anyFocused && shortcutsEnabled
        if shouldEnable {
            // Register handlers lazily to avoid installing Carbon hotkeys during background/inactive launch.
            GlobalKeyboardShortcutsCoordinator.shared.ensureHandlersRegistered()
        }
        KeyboardShortcuts.isEnabled = shouldEnable
    }

    // MARK: - Window Lookup Helpers (for MCP routing)

    /// Lookup a window by its ID.
    func window(withID id: Int) -> WindowState? {
        allWindows.first { $0.windowID == id }
    }

    /// Check if a window with the given ID exists.
    func hasWindow(id: Int) -> Bool {
        allWindows.contains { $0.windowID == id }
    }

    /// Check if a window exists and has MCP tools enabled.
    func hasWindowWithMCPEnabled(_ id: Int) -> Bool {
        allWindows.contains { $0.windowID == id && $0.mcpServer.windowToolsEnabled }
    }

    /// Get a window only if it exists and has MCP tools enabled.
    func mcpEnabledWindow(withID id: Int) -> WindowState? {
        allWindows.first { $0.windowID == id && $0.mcpServer.windowToolsEnabled }
    }

    /// Get the first window that has MCP tools enabled.
    func firstMCPEnabledWindow() -> WindowState? {
        allWindows.first { $0.mcpServer.windowToolsEnabled }
    }

    /// Returns window count and multi-window mode status in a single call.
    func windowCountAndMode() -> (count: Int, isMultiWindowActive: Bool) {
        (allWindows.count, allWindows.count > 1)
    }

    // MARK: - App Termination

    /// The names, by ID, of the read-only workspaces with edits that a quit would lose, and the first window with such
    /// edits. A closing window is past its own question.
    func readOnlyEditsAtRiskOnQuit() -> (names: [UUID: String], firstWindow: WindowState?) {
        var names: [UUID: String] = [:]
        var firstWindow: WindowState?
        for window in allWindows where !window.isClosing {
            let edits = window.workspaceManager.readOnlyEditsAtRisk()
            guard !edits.isEmpty else { continue }
            firstWindow = firstWindow ?? window
            names.merge(edits) { first, _ in first }
        }
        return (names, firstWindow)
    }

    /// Signals that the app is terminating. Call this at the START of applicationWillTerminate
    /// to prevent SwiftUI observation crashes during shutdown.
    nonisolated func signalTermination() {
        // Use MainActor.assumeIsolated since this is called from applicationWillTerminate
        // which runs on the main thread, but Swift doesn't know that statically.
        MainActor.assumeIsolated {
            let restoringCount = self.restorePersistenceGate.restoringWindowIDs.count
            if !self.isTerminating, !self.restoreQueue.isEmpty || restoringCount > 0 {
                windowRestoreLog.warning(
                    "Quitting before launch restore finished: \(self.restoreQueue.count) saved windows haven't reopened and \(restoringCount) are still restoring. They stay in the session file."
                )
            }
            self.closingWindowReferences.removeAll { $0.value == nil }
            self.terminationWindowSnapshot = self.deduplicatedWindows(
                self.terminationWindowSnapshot +
                    self.allWindows +
                    self.closingWindowReferences.compactMap(\.value)
            )
            self.isTerminating = true
            // Cancel any pending focus/workspace change notifications that might trigger updates
            self.cancellablesDuringTermination()
        }
    }

    #if DEBUG
        /// Puts the manager in the launch state before the saved window session has loaded,
        /// without reading a session file.
        func beginRestoreSessionLoadForTesting() {
            restorePersistenceGate.beginRestoreSessionLoad()
        }

        /// Finishes a load begun with `beginRestoreSessionLoadForTesting()` the way a loaded
        /// session file does, handing `entries` to the registered windows.
        func finishRestoreSessionLoadForTesting(entries: [WindowSessionEntry]) {
            installLoadedRestoreEntries(entries)
        }

        /// The snapshot a session save would write now, whether or not the gate defers the save.
        func captureCurrentSessionForTesting() -> WindowSessionSnapshot {
            captureCurrentSession()
        }

        /// Clears the launch restore state a test left behind, so later tests start without queued
        /// entries, a held persistence gate, or an unanswered window request.
        func resetLaunchRestoreForTesting() {
            restoreQueue.removeAll()
            restorePersistenceGate = WindowSessionRestorePersistenceGate()
            windowIDsOpenedForCallers.removeAll()
            launchRestoreDriverStarted = false
            launchRestoreOpenInFlight = false
            launchRestoreDoneLogged = false
            launchRestoreFocusReturnWindow = nil
            restoringEntryWorkspaceIDByWindowID.removeAll()
            // A window request the test left unanswered must not be satisfied by a later test's window.
            for waiterID in windowOpenWaiters.map(\.id) {
                cancelWindowOpenWaiter(id: waiterID, error: CancellationError())
            }
        }

        func setTerminatingForTesting(_ isTerminating: Bool) {
            self.isTerminating = isTerminating
            if !isTerminating {
                terminationWindowSnapshot.removeAll()
                saveDeadline = nil
            }
        }
    #endif

    /// Cancels Combine subscriptions and clears state that could trigger updates during shutdown.
    private func cancellablesDuringTermination() {
        focusCancellables.removeAll()
        // Clear callbacks that might trigger view updates
        for window in allWindows {
            window.onFocusChanged = nil
        }
    }

    // MARK: - MCP Server Coordination

    /// Stops MCP servers in **all** windows (unconditionally).
    /// During teardown, "running" state can be stale; we just want tools off.
    func stopAllServers() async {
        let windowIDs = allWindows.map(\.windowID)
        await withTaskGroup(of: Void.self) { group in
            for windowID in windowIDs {
                group.addTask { @MainActor [weak self] in
                    guard let self, let ws = window(withID: windowID) else { return }
                    await ws.mcpServer.stopServer()
                }
            }
        }
    }

    func stopCodexSessionsAndSignOut() async -> CodexManagedAuthLogoutResult {
        let participants: [any CodexManagedSessionShutdownParticipant] = allWindows.map(\.agentModeViewModel)
        return await CodexManagedLogoutCoordinator.shared.stopSessionsAndSignOut(
            participants: participants,
            additionalTeardown: {
                await CodexModelPollingService.shared.suspendForManagedSignOut()
            },
            failedLogoutRecovery: {
                await CodexModelPollingService.shared.resumeAfterManagedAuthentication()
            }
        )
    }

    /// Saves the workspaces and stops everything that could still change them. An agent can write to a workspace
    /// until it has stopped, so its last edits are kept after that. Call it after `signalTermination()`.
    func saveAndStopForTermination() async {
        // The shutdown lets go of the windows that are closing, but their agents can have written too.
        let windows = terminationWindowSnapshot
        defer { terminationWindowSnapshot.removeAll() }
        await saveWorkspacesBeforeShutdown()
        // Agent processes end before the MCP servers, so they are reaped and not orphaned.
        await shutdownAllAgentSessions()
        await stopAllServers()
        terminationWindowSnapshot = windows
        await saveWorkspacesBeforeShutdown(limit: .seconds(1))
    }

    /// Saves the open workspaces once more, waits for the saves of closing windows, and keeps the edits that
    /// these saves don't cover, such as those in a workspace that no window shows. Call it after
    /// `signalTermination()`. A save can ignore cancellation, so at `limit` the quit goes on without it.
    func saveWorkspacesBeforeShutdown(limit: Duration = .seconds(3)) async {
        let deadline = ContinuousClock.now.advanced(by: limit)
        saveDeadline = deadline
        let managers = terminationWindowSnapshot.map(\.workspaceManager)
        managers.forEach { $0.flushEditors() }
        // A window that has left the list scheduled its own save when it closed.
        allWindows.forEach { $0.workspaceManager.startTimerSave() }

        let (results, result) = AsyncStream.makeStream(of: Bool.self)
        let saves = Task {
            await withTaskGroup(of: Void.self) { group in
                for manager in managers {
                    group.addTask { @MainActor in
                        await manager.keepEditsInJournal()
                        await manager.waitForSaves()
                    }
                }
            }
            result.yield(true)
        }
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            result.yield(false)
        }
        defer { timer.cancel() }
        guard await results.first(where: { _ in true }) != true else { return }
        saves.cancel()
        managers.forEach { $0.cancelSavesLeftAtQuit() }
    }

    /// Shuts down all agent processes (Claude CLI, Codex app-server) and stops every Oracle across every window.
    /// Called during app termination to prevent orphaned child processes.
    /// Safe to call after `signalTermination()` — fences new work and joins provider/process
    /// teardown before MCP servers stop.
    func shutdownAllAgentSessions() async {
        closingWindowReferences.removeAll { $0.value == nil }
        let windows = deduplicatedWindows(
            terminationWindowSnapshot + allWindows + closingWindowReferences.compactMap(\.value)
        )
        defer { terminationWindowSnapshot.removeAll() }
        let participatingWindowIdentities = Set(windows.map(ObjectIdentifier.init))

        // Runs beside everything below, so an Oracle that is slow to stop doesn't add to the longest quit.
        async let oracles: Void = withTaskGroup(of: Void.self) { group in
            for window in windows {
                group.addTask { @MainActor [window] in
                    await window.oracleViewModel.stopAnswersForTermination()
                }
            }
        }

        // The strong snapshot owns every participant until both independently scheduled shutdown
        // paths have joined. A cancellation-ignoring Context Builder operation must not prevent
        // Agent Mode from reaching its provider process owners.
        await withTaskGroup(of: Void.self) { group in
            for window in windows {
                group.addTask { @MainActor [window] in
                    await window.contextBuilderAgentViewModel.shutdownForAppTermination()
                }
                group.addTask { @MainActor [window] in
                    await window.agentModeViewModel.prepareForWindowClose()
                }
            }
        }
        closingWindowReferences.removeAll { reference in
            guard let window = reference.value else { return true }
            return participatingWindowIdentities.contains(ObjectIdentifier(window))
        }
        // Stop dedicated CLI model polling so background refreshes cannot race shutdown.
        await CodexModelPollingService.shared.shutdown()
        // Each waits for its running check, up to a limit. They wait together, so the quit waits for one limit at most.
        async let openCode: Void = OpenCodeACPModelPollingService.shared.shutdown()
        async let cursor: Void = CursorACPModelPollingService.shared.shutdown()
        async let grokBuild: Void = GrokBuildACPModelPollingService.shared.shutdown()
        async let antigravity: Void = AntigravityModelDiscovery.checks.shutdown()
        _ = await (openCode, cursor, grokBuild, antigravity, oracles)
    }

    private func deduplicatedWindows(_ windows: [WindowState]) -> [WindowState] {
        var seenWindowIdentities: Set<ObjectIdentifier> = []
        return windows.filter { window in
            seenWindowIdentities.insert(ObjectIdentifier(window)).inserted
        }
    }

    // MARK: - Instance Number Management

    /// Records that a window switched to a given workspace and assigns a new sticky instance number.
    /// Returns the assigned number, or nil if workspace is nil.
    @discardableResult
    func recordWorkspaceSwitch(forWindowID windowID: Int, to workspace: WorkspaceModel?) -> Int? {
        // Skip during termination to prevent observation crashes
        guard !isTerminating else { return nil }

        // Preserve previous assignment in history (for reclaim) and clear current assignment
        if let prev = assignedInstanceByWindowID[windowID] {
            var perWS = windowWorkspaceNumberHistory[windowID] ?? [:]
            perWS[prev.workspaceID] = prev.number
            windowWorkspaceNumberHistory[windowID] = perWS
            assignedInstanceByWindowID.removeValue(forKey: windowID)
        }

        guard let ws = workspace else {
            NotificationCenter.default.post(
                name: .repoPromptWindowInstanceNumberDidChange,
                object: nil,
                userInfo: ["windowID": windowID, "number": NSNull()]
            )
            return nil
        }

        let wsID = ws.id

        // 1) Try to reclaim a remembered number for this window and workspace if not occupied
        if let remembered = windowWorkspaceNumberHistory[windowID]?[wsID] {
            let isOccupied = assignedInstanceByWindowID.contains { otherWindowID, current in
                otherWindowID != windowID && current.workspaceID == wsID && current.number == remembered
            }
            if !isOccupied {
                let assignedNumber = remembered
                assignedInstanceByWindowID[windowID] = (workspaceID: wsID, number: assignedNumber)
                // Ensure 'next' is beyond assigned
                let currentNext = nextInstanceNumberByWorkspace[wsID] ?? 1
                if assignedNumber >= currentNext {
                    nextInstanceNumberByWorkspace[wsID] = assignedNumber + 1
                }
                NotificationCenter.default.post(
                    name: .repoPromptWindowInstanceNumberDidChange,
                    object: nil,
                    userInfo: ["windowID": windowID, "number": assignedNumber]
                )
                return assignedNumber
            }
        }

        // 2) Try to consume a restored instance number for this workspace
        var assignedNumber: Int
        if var restored = restoredInstanceNumbersByWorkspace[wsID], !restored.isEmpty {
            assignedNumber = restored.removeFirst()
            restoredInstanceNumbersByWorkspace[wsID] = restored
        } else if let next = nextInstanceNumberByWorkspace[wsID] {
            // 3) Fallback: assign from the monotonic counter (only if seeded from valid data)
            assignedNumber = next
            nextInstanceNumberByWorkspace[wsID] = next + 1
        } else {
            // 4) Completely new workspace (fresh install or newly created)
            // Start numbering at 1
            assignedNumber = 1
            nextInstanceNumberByWorkspace[wsID] = 2
        }

        // Ensure the "next" counter is ahead of whatever we assigned
        let currentNext = nextInstanceNumberByWorkspace[wsID] ?? 1
        if assignedNumber >= currentNext {
            nextInstanceNumberByWorkspace[wsID] = assignedNumber + 1
        }

        assignedInstanceByWindowID[windowID] = (workspaceID: wsID, number: assignedNumber)

        NotificationCenter.default.post(
            name: .repoPromptWindowInstanceNumberDidChange,
            object: nil,
            userInfo: ["windowID": windowID, "number": assignedNumber]
        )
        return assignedNumber
    }

    /// Current assigned instance number for a given window ID, if any.
    func currentInstanceNumber(forWindowID windowID: Int) -> Int? {
        assignedInstanceByWindowID[windowID]?.number
    }

    /// Clears the instance assignment for a given window.
    func clearInstanceAssignment(forWindowID windowID: Int) {
        if let prev = assignedInstanceByWindowID.removeValue(forKey: windowID) {
            // Remember last number for reclaim (within this window's lifetime)
            var perWS = windowWorkspaceNumberHistory[windowID] ?? [:]
            perWS[prev.workspaceID] = prev.number
            windowWorkspaceNumberHistory[windowID] = perWS

            // Skip notifications during termination to prevent observation crashes
            guard !isTerminating else { return }

            NotificationCenter.default.post(
                name: .repoPromptWindowInstanceNumberDidChange,
                object: nil,
                userInfo: ["windowID": windowID, "number": NSNull()]
            )
        }
    }

    /// Computes a display name for the specified window, appending " (N)" when N ≥ 2.
    func displayName(for window: WindowState) -> String {
        guard let ws = window.workspaceManager.activeWorkspace else {
            return WindowTitleFormatter.defaultTitle
        }

        // Default/system workspace: always show the app name and never append the number
        if ws.isSystemWorkspace {
            return WindowTitleFormatter.defaultTitle
        }

        let base = ws.name
        if let n = currentInstanceNumber(forWindowID: window.windowID), n >= 2 {
            return "\(base) (\(n))"
        } else {
            return base
        }
    }
}

extension Notification.Name {
    /// Posted when a window's sticky instance number changes.
    /// userInfo: ["windowID": Int, "number": Int or NSNull()]
    static let repoPromptWindowInstanceNumberDidChange = Notification.Name("repoPromptWindowInstanceNumberDidChange")
}
