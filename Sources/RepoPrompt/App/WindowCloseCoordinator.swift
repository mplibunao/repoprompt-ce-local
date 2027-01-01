import AppKit
import Foundation

enum WindowCloseDecision: Equatable {
    case allow
    case confirm(WindowCloseConfirmation)
    case denyDuplicatePrompt
}

enum WindowCloseAuthorization: Equatable {
    case userConfirmed
    case workspaceDelete
    case system
}

struct WindowCloseActivityItem: Equatable, Hashable {
    let id: String
    let count: Int
    let singularLabel: String
    let pluralLabel: String

    func formattedCount() -> String {
        let label = count == 1 ? singularLabel : pluralLabel
        return "\(count) \(label)"
    }
}

struct WindowCloseImpactSnapshot: Equatable {
    let isTerminating: Bool
    let activeItems: [WindowCloseActivityItem]
    let mcp: WindowMCPCloseSafetyState
}

struct WindowCloseConfirmation: Equatable {
    let title: String
    let message: String
    let confirmButtonTitle: String
}

@MainActor
final class WindowCloseCoordinator {
    typealias ConfirmationPresenter = @MainActor (
        WindowCloseConfirmation,
        NSWindow,
        @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) -> NSAlert?

    private struct PendingCloseAttempt {
        let id: UUID
        let confirmation: WindowCloseConfirmation
    }

    weak var windowState: WindowState?
    var presentConfirmation: ConfirmationPresenter = WindowCloseCoordinator.presentConfirmationSheet
    private var pendingAuthorization: WindowCloseAuthorization?
    private var pendingConfirmation: PendingCloseAttempt?
    private var presentedAlert: NSAlert?

    init(windowState: WindowState? = nil) {
        self.windowState = windowState
    }

    func requestClose(for window: NSWindow, authorization: WindowCloseAuthorization?) {
        pendingAuthorization = authorization
        // AppKit can refuse the close before it asks the delegate.
        defer { pendingAuthorization = nil }
        window.performClose(nil)
    }

    func handleCloseAttempt(for window: NSWindow) -> WindowCloseDecision {
        guard let windowState else {
            return .allow
        }

        if WindowStatesManager.shared.isTerminating {
            clearPendingSheetIfNeeded()
            pendingAuthorization = nil
            return .allow
        }

        let authorization = consumeAuthorization()
        // Only an answer ends the open question, even if nothing is at risk anymore.
        guard authorization != nil || pendingConfirmation == nil else { return .denyDuplicatePrompt }

        let snapshot = windowState.makeCloseImpactSnapshot()
        // The other users of the snapshot must not store the editors' text, so the edits aren't part of it.
        let readOnlyEdits = authorization == nil ? windowState.workspaceManager.readOnlyEditsAtRisk() : [:]
        let decision = Self.decide(snapshot: snapshot, authorization: authorization, readOnlyEdits: readOnlyEdits)

        if case let .confirm(confirmation) = decision {
            ask(confirmation, for: window)
        }
        return decision
    }

    func beginClose() {
        clearPendingSheetIfNeeded()
        pendingAuthorization = nil
    }

    func windowWillClose() {
        clearPendingSheetIfNeeded()
        pendingAuthorization = nil
    }

    /// `readOnlyEdits` has the names, by ID, of the read-only workspaces whose edits the close would lose.
    static func decide(
        snapshot: WindowCloseImpactSnapshot,
        authorization: WindowCloseAuthorization?,
        readOnlyEdits: [UUID: String]
    ) -> WindowCloseDecision {
        if snapshot.isTerminating {
            return .allow
        }

        if authorization != nil {
            return .allow
        }

        let activeItems = activeItems(for: snapshot)
        if !activeItems.isEmpty || !readOnlyEdits.isEmpty {
            return .confirm(closeConfirmation(activeItems: activeItems, readOnlyEdits: readOnlyEdits))
        }

        return .allow
    }

    private func consumeAuthorization() -> WindowCloseAuthorization? {
        let authorization = pendingAuthorization
        pendingAuthorization = nil
        return authorization
    }

    static func makeConfirmationAlert(for confirmation: WindowCloseConfirmation) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message
        alert.alertStyle = .warning
        let confirmButton = alert.addButton(withTitle: confirmation.confirmButtonTitle)
        confirmButton.hasDestructiveAction = true
        // Clear Return so a reflex keypress does not terminate running sessions or lose edits.
        confirmButton.keyEquivalent = ""
        let cancelButton = alert.addButton(withTitle: "Cancel")
        cancelButton.keyEquivalent = "\u{1b}"
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }

    private static func presentConfirmationSheet(
        _ confirmation: WindowCloseConfirmation,
        for window: NSWindow,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) -> NSAlert? {
        let alert = makeConfirmationAlert(for: confirmation)
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                completion(response)
            }
        }
        return alert
    }

    private func ask(_ confirmation: WindowCloseConfirmation, for window: NSWindow) {
        let attempt = PendingCloseAttempt(id: UUID(), confirmation: confirmation)
        pendingConfirmation = attempt

        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self, weak windowState] response in
            guard let self, pendingConfirmation?.id == attempt.id else { return }

            pendingConfirmation = nil
            presentedAlert = nil

            guard let windowState,
                  windowState.nsWindow != nil,
                  !windowState.isClosing
            else {
                return
            }

            if response == .alertFirstButtonReturn {
                windowState.requestClose(authorization: .userConfirmed)
            } else if response == .abort {
                // AppKit ends the sheet before it asks the app about a quit. The run loop is in its default mode again only
                // when the quit question is over and the app goes on running, so ask then if something is still at risk.
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated {
                        guard !windowState.isClosing, let window = windowState.nsWindow else { return }
                        _ = self.handleCloseAttempt(for: window)
                    }
                }
            }
        }

        let alert = presentConfirmation(confirmation, window, handleResponse)
        if pendingConfirmation?.id == attempt.id {
            presentedAlert = alert
        }
    }

    private func clearPendingSheetIfNeeded() {
        pendingConfirmation = nil
        if let alert = presentedAlert,
           let parent = alert.window.sheetParent
        {
            parent.endSheet(alert.window, returnCode: .cancel)
        }
        presentedAlert = nil
    }

    private static func activeItems(for snapshot: WindowCloseImpactSnapshot) -> [WindowCloseActivityItem] {
        var items = snapshot.activeItems.filter { $0.count > 0 }
        if snapshot.mcp.activeExecutionCount > 0 {
            items.append(
                WindowCloseActivityItem(
                    id: "mcp-active-execution",
                    count: snapshot.mcp.activeExecutionCount,
                    singularLabel: "active MCP tool execution",
                    pluralLabel: "active MCP tool executions"
                )
            )
        }
        return items.sorted { $0.id < $1.id }
    }

    private static func closeConfirmation(
        activeItems: [WindowCloseActivityItem],
        readOnlyEdits: [UUID: String]
    ) -> WindowCloseConfirmation {
        let activeWork = activeItems.isEmpty
            ? nil : "Closing this window will terminate \(summaryText(for: activeItems))."
        let question = readOnlyEdits.isEmpty
            ? "Do you want to continue?" : lossWarning(for: readOnlyEdits, exit: "Closing this window")
        return WindowCloseConfirmation(
            title: "Close Window?",
            message: [activeWork, question].compactMap(\.self).joined(separator: " "),
            confirmButtonTitle: activeItems.isEmpty ? "Close Anyway" : "Close and End Sessions"
        )
    }

    /// Two workspaces can share a name, and then the warning says it twice.
    static func lossWarning(for readOnlyEdits: [UUID: String], exit: String) -> String {
        let names = readOnlyEdits.values.sorted()
        // The sentence around the names is English in every locale.
        let list = names.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return "\(list) \(names.count == 1 ? "is" : "are") read-only. \(exit) may lose unsaved edits. Cancel and copy them first."
    }

    private static func summaryText(for items: [WindowCloseActivityItem]) -> String {
        items
            .filter { $0.count > 0 }
            .map { $0.formattedCount() }
            .joined(separator: " and ")
    }
}
