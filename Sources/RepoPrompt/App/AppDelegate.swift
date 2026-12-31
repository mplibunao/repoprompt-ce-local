import Cocoa
import Combine
import Darwin
import Logging
import Sparkle
import SwiftUI

private let appDelegateLog = Logger(label: "com.repoprompt.app.delegate")

#if DEBUG
    private var appDelegateDebugLoggingEnabled = false
    private func appDelegateDebugLog(_ message: @autoclosure () -> String) {
        guard appDelegateDebugLoggingEnabled else { return }
        print("[AppDelegate] \(message())")
    }
#else
    private func appDelegateDebugLog(_ message: @autoclosure () -> String) {}
#endif

/// Decides whether the app may quit. It asks first if the quit would lose edits in a read-only workspace.
@MainActor
final class AppQuitCoordinator {
    var findReadOnlyEdits: @MainActor () -> (names: [UUID: String], firstWindow: WindowState?) = {
        WindowStatesManager.shared.readOnlyEditsAtRiskOnQuit()
    }

    var presentConfirmation: @MainActor (WindowCloseConfirmation) -> NSApplication.ModalResponse = runConfirmationAlert
    var interruptConfirmation: @MainActor () -> Void = { NSApp.abortModal() }
    /// Prevents re-entrant termination (Cmd+Q twice, menu + dock quit, etc.)
    private var terminationInProgress = false
    private var isAsking = false
    private var isSignaled = false

    /// Runs `beginShutdown` unless the user cancels the quit. It runs only once, however often a quit is requested.
    func admitTermination(beginShutdown: () -> Void) -> NSApplication.TerminateReply {
        guard !terminationInProgress else { return .terminateLater }
        guard !isAsking else { return .terminateCancel }
        if !isSignaled {
            let (readOnlyEdits, firstWindow) = findReadOnlyEdits()
            guard readOnlyEdits.isEmpty || isConfirmed(readOnlyEdits) else {
                bringForward(firstWindow)
                return .terminateCancel
            }
        }
        terminationInProgress = true
        beginShutdown()
        return .terminateLater
    }

    /// Whoever stops the app with a signal may not be there to answer. So the quit asks nothing, and a question
    /// that is open ends. While the question is open or the shutdown runs, `terminate` would end the app at once,
    /// without asking the delegate and without the saves.
    func terminateOnSignal(_ terminate: () -> Void) {
        guard !terminationInProgress else { return }
        isSignaled = true
        if isAsking {
            interruptConfirmation()
        } else {
            terminate()
            // AppKit can refuse the quit before it asks the delegate.
            isSignaled = false
        }
    }

    private func isConfirmed(_ readOnlyEdits: [UUID: String]) -> Bool {
        isAsking = true
        defer { isAsking = false }
        let response = presentConfirmation(WindowCloseConfirmation(
            title: "Quit RepoPrompt CE?",
            message: WindowCloseCoordinator.lossWarning(for: readOnlyEdits, exit: "Quitting"),
            confirmButtonTitle: "Quit Anyway"
        ))
        return response == .alertFirstButtonReturn || isSignaled
    }

    private func bringForward(_ window: WindowState?) {
        guard let window, !window.isClosing, let nsWindow = window.nsWindow else { return }
        if nsWindow.isMiniaturized {
            nsWindow.deminiaturize(nil)
        }
        nsWindow.makeKeyAndOrderFront(nil)
    }

    private static func runConfirmationAlert(_ confirmation: WindowCloseConfirmation) -> NSApplication.ModalResponse {
        let alert = WindowCloseCoordinator.makeConfirmationAlert(for: confirmation)
        // The sheet of a closing window lets a quit through. This alert is about a quit already.
        alert.window.preventsApplicationTerminationWhenModal = true
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }
}

@MainActor
class AppDelegate: NSObject, ObservableObject, NSApplicationDelegate {
    typealias GlobalMCPRegistrationOperation = @MainActor @Sendable () async throws -> Void
    typealias DomainRuntimeShutdownOperation = @Sendable () async -> Void
    private let quitCoordinator = AppQuitCoordinator()
    private let dockMenuController = DockMenuController()
    /// The app delegate retains signal routing so its Dispatch sources remain active for the
    /// entire application lifetime.
    private lazy var terminationSignalRouter = AppTerminationSignalRouter(
        observer: DispatchTerminationSignalObserver()
    ) { [quitCoordinator] in
        quitCoordinator.terminateOnSignal { NSApp.terminate(nil) }
    }

    /// App startup owns one explicit registration attempt; readiness only observes it.
    private var domainRuntimeStartupTask: Task<Void, Never>?
    private(set) var domainRuntimeStartupFailureDescription: String?
    private var globalMCPRegistrationOperation: GlobalMCPRegistrationOperation = {
        try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
        try await WindowState.sharedMCPService.start()
    }

    private var domainRuntimeShutdownOperation: DomainRuntimeShutdownOperation = {
        _ = await AppDomainRuntimeComposition.shared.runtime.shutdown()
    }

    // MARK: - Global references

    let sparkleManager: SparkleUpdaterManager
    private let sparkleFeedDelegate: SparkleUpdateFeedDelegate
    private let sparkleVersionDisplay: SparkleVersionDisplay

    /// NEW: weak reference injected by `RepoPromptApp`
    weak var windowStatesManager: WindowStatesManager?

    /// Additional global toggles
    let debugMode: Bool = false

    static var appCounter = 0

    // MARK: - Init

    override init() {
        appDelegateDebugLog("Appcounter \(AppDelegate.appCounter)")
        AppDelegate.appCounter += 1

        // Clean any corrupt Sparkle preferences before initializing
        SparkleUpdaterManager.cleanCorruptPreferences()

        // Initialize Sparkle updater
        let feedDelegate = SparkleUpdateFeedDelegate()
        sparkleFeedDelegate = feedDelegate
        let versionDisplay = SparkleVersionDisplay()
        sparkleVersionDisplay = versionDisplay
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: feedDelegate,
            userDriverDelegate: versionDisplay
        )
        sparkleManager = SparkleUpdaterManager(updaterController: updaterController)
        SparkleUpdaterManager.shared = sparkleManager

        // super.init
        super.init()
    }

    // MARK: - Global MCP startup

    /// The production startup seam for process-owned application registrations.
    /// Repeated callers join the one app-lifetime attempt instead of retrying or logging.
    @discardableResult
    func startGlobalMCPServiceRegistration() -> Task<Void, Never> {
        if let domainRuntimeStartupTask {
            return domainRuntimeStartupTask
        }

        domainRuntimeStartupFailureDescription = nil
        let registrationOperation = globalMCPRegistrationOperation
        let task = Task { @MainActor [weak self, registrationOperation] in
            do {
                try await registrationOperation()
            } catch {
                let description = String(reflecting: error)
                self?.domainRuntimeStartupFailureDescription = description
                appDelegateLog.error("Global MCP domain service registration failed: \(description)")
            }
        }
        domainRuntimeStartupTask = task
        return task
    }

    #if DEBUG
        func setGlobalMCPRegistrationOperationForTesting(
            _ operation: @escaping GlobalMCPRegistrationOperation
        ) {
            precondition(domainRuntimeStartupTask == nil, "Registration operation must be injected before startup")
            globalMCPRegistrationOperation = operation
        }

        func setDomainRuntimeShutdownOperationForTesting(
            _ operation: @escaping DomainRuntimeShutdownOperation
        ) {
            domainRuntimeShutdownOperation = operation
        }

        func shutdownDomainRuntimeForTerminationForTesting() async {
            await shutdownDomainRuntimeForTermination()
        }
    #endif

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchConfiguration = AppLaunchConfiguration.current
        ProcessTermination.resetAppTerminationFastPath()
        terminationSignalRouter.install()

        if launchConfiguration.isUITestSession {
            NSApp.setActivationPolicy(.regular)
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        // Prevent crashes from broken pipes when a peer closes unexpectedly
        signal(SIGPIPE, SIG_IGN)

        AppearanceController.shared.applyFromGlobalSettings()

        // ───────────────────────────────────────────────────
        // Start the runtime and publish both application-scoped MCP services before
        // any connection can report a complete catalog. Readiness is observation-only.
        startGlobalMCPServiceRegistration()
        if !launchConfiguration.suppressesNonessentialLaunchSideEffects {
            // Request notification authorization
            Task {
                await NotificationService.shared.requestAuthorization()
            }

            // Validate Codex prompts on app launch (if previously installed)
            Task.detached(priority: .utility) {
                await MCPPromptValidationService.shared.validateCodexPromptsOnLaunch()
            }
        }

        #if DEBUG
            sparkleManager.startUpdater()
            if !launchConfiguration.suppressesNonessentialLaunchSideEffects {
                Task {
                    // Ensure the user-space CLI symlink is available for external tools
                    CLISymlinkManagerUserSpace.ensureLocalSymlink()
                }
            }
            return
        #else
            sparkleManager.startUpdater()

            ApplicationSecurity.startMonitoring()
            ApplicationSecurity.enableAntiDebugging()

            Task {
                CLISymlinkManagerUserSpace.ensureLocalSymlink()
            }
        #endif
    }

    // MARK: - Application Lifecycle

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        dockMenuController.makeMenu()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitCoordinator.admitTermination { beginShutdown(sender) }
    }

    private func beginShutdown(_ sender: NSApplication) {
        // 1) Signal termination FIRST to prevent observation crashes.
        // This stops SwiftUI from trying to update views with deallocated objects
        // during the shutdown sequence (fixes EXC_BAD_ACCESS in ObservationRegistrar).
        WindowStatesManager.shared.signalTermination()
        ProcessTermination.beginAppTerminationFastPath()

        // 2) Persist the final restorable window session before async shutdown begins.
        // Using .terminateLater lets us do async work without deadlocking.
        Task { @MainActor in
            if !AppLaunchConfiguration.current.suppressesWindowPersistence {
                await WindowStatesManager.shared.persistWindowSessionImmediately(reason: "appShouldTerminate")
            }

            // 3) Save the open workspaces and stop the agents while the windows and the runtime still work.
            await WindowStatesManager.shared.saveAndStopForTermination()
            await shutdownDomainRuntimeForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        print("Application is terminating...")

        // Defensive fallback: ensure termination flag is set and session is persisted.
        // These are fast, synchronous, and idempotent.
        WindowStatesManager.shared.signalTermination()
        ProcessTermination.beginAppTerminationFastPath()
        if !AppLaunchConfiguration.current.suppressesWindowPersistence {
            WindowStatesManager.shared.persistWindowSession(reason: "appWillTerminate")
        }
    }

    // MARK: - App Teardown

    private func shutdownDomainRuntimeForTermination() async {
        domainRuntimeStartupTask?.cancel()
        await domainRuntimeShutdownOperation()
    }

    func tearDown() async {
        // Put any global-level teardown logic here
        // e.g. flush analytics, etc.
        print("Application teardown completed")
    }
}
