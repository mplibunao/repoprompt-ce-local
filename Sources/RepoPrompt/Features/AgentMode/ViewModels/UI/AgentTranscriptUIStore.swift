import Foundation
import SwiftUI

/// The transcript pane's content: the chat's rows, or a state that explains their absence.
enum AgentTranscriptPanePresentation: Equatable {
    /// The chat's messages or archived history.
    case transcript
    /// The tab's saved chat is still loading.
    case restoring
    /// The new-chat screen, for a tab without a chat or with an empty one.
    case welcome
    /// The tab's saved chat couldn't be read. The pane offers Retry, in place of any rows the
    /// session gained since, which aren't part of the saved chat.
    case unavailable
    /// Another window has the tab's chat.
    case inOtherWindow(AgentChatInOtherWindow, showsMessageBox: Bool)
}

struct AgentTranscriptUISnapshot: Equatable {
    var currentTabID: UUID?
    var presentation: AgentTranscriptPresentationSnapshot
    var panePresentation: AgentTranscriptPanePresentation
    var isHydrated: Bool
    var presentationRevision: Int
    var followBindingState: AgentModeViewModel.ActiveTranscriptFollowBindingState
    var activeSessionLoadInProgressTabID: UUID?
    var activeBashLiveExecutionByItemID: [UUID: AgentModeViewModel.BashLiveExecutionState]
    var runtimeFooterByItemID: [UUID: AgentMessageRuntimeFooter]
    var fallbackFollowArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState
    var archivedBlocks: [AgentTranscriptRenderBlock]

    static let empty = AgentTranscriptUISnapshot(
        currentTabID: nil,
        presentation: .empty,
        // The view falls back to `.empty` before Agent Mode publishes for its tab, which says
        // nothing about whether that tab has a chat, so it must not show the new-chat screen.
        panePresentation: .restoring,
        isHydrated: false,
        presentationRevision: 0,
        followBindingState: .init(),
        activeSessionLoadInProgressTabID: nil,
        activeBashLiveExecutionByItemID: [:],
        runtimeFooterByItemID: [:],
        fallbackFollowArmingState: .armed,
        archivedBlocks: []
    )

    /// Custom equality uses `presentationRevision` as a cheap fingerprint for
    /// the full `AgentTranscriptPresentationSnapshot`. The revision is bumped
    /// by `AgentModeViewModel` whenever the presentation content changes, so
    /// matching revisions (and matching tab scope) imply identical rows /
    /// blocks / anchors without walking the large arrays. Other fields remain
    /// compared directly because they can change independently of the
    /// transcript presentation (follow state, live bash, runtime footers,
    /// archived blocks, etc.).
    static func == (lhs: AgentTranscriptUISnapshot, rhs: AgentTranscriptUISnapshot) -> Bool {
        lhs.currentTabID == rhs.currentTabID
            && lhs.presentationRevision == rhs.presentationRevision
            && lhs.presentation.tabID == rhs.presentation.tabID
            && lhs.panePresentation == rhs.panePresentation
            && lhs.isHydrated == rhs.isHydrated
            && lhs.followBindingState == rhs.followBindingState
            && lhs.activeSessionLoadInProgressTabID == rhs.activeSessionLoadInProgressTabID
            && lhs.fallbackFollowArmingState == rhs.fallbackFollowArmingState
            && lhs.activeBashLiveExecutionByItemID == rhs.activeBashLiveExecutionByItemID
            && lhs.runtimeFooterByItemID == rhs.runtimeFooterByItemID
            && lhs.archivedBlocks == rhs.archivedBlocks
    }
}

/// Where a row's card reads and records the user's choice.
struct AgentTranscriptDisclosureScope {
    let store: AgentTranscriptUIStore
    let tabID: UUID
    let itemID: UUID

    @MainActor
    var choice: Bool? {
        store.disclosureChoice(tabID: tabID, itemID: itemID)
    }

    @MainActor
    func record(_ isExpanded: Bool) {
        store.setDisclosureChoice(isExpanded, tabID: tabID, itemID: itemID)
    }
}

extension EnvironmentValues {
    @Entry var agentTranscriptDisclosureScope: AgentTranscriptDisclosureScope?
}

/// A card's open or closed state. A write through `$isExpanded` records the user's choice. Assign
/// `isExpanded` for the card's own change, which applies only while no choice is stored. Use this for
/// at most one control per row: the choice is stored per item, so two controls would share it.
@MainActor
@propertyWrapper
struct AgentTranscriptDisclosure: DynamicProperty {
    @Environment(\.agentTranscriptDisclosureScope) private var scope
    @State private var initialValue: Bool
    /// Nil until this mounted card changes. A card rebuilt with a stored choice can be set to its own
    /// default, and only a change from nil makes SwiftUI redraw it then.
    @State private var localChange: Bool?

    init(wrappedValue: Bool) {
        _initialValue = State(initialValue: wrappedValue)
    }

    private var current: Bool {
        // Read before the stored choice: a `localChange` write redraws only the views whose body
        // read it, and the store isn't observed.
        let local = localChange ?? initialValue
        return scope?.choice ?? local
    }

    var wrappedValue: Bool {
        get { current }
        nonmutating set {
            guard scope?.choice == nil else { return }
            localChange = newValue
        }
    }

    var projectedValue: Binding<Bool> {
        Binding(
            get: { current },
            set: { isExpanded in
                scope?.record(isExpanded)
                localChange = isExpanded
            }
        )
    }
}

@MainActor
final class AgentTranscriptUIStore: ObservableObject {
    @Published private(set) var snapshot: AgentTranscriptUISnapshot = .empty

    /// Cards the user opened or closed, by tab and transcript item. Not published, so a choice
    /// redraws only its own card.
    private var disclosureChoices: [UUID: [UUID: Bool]] = [:]

    func disclosureChoice(tabID: UUID, itemID: UUID) -> Bool? {
        disclosureChoices[tabID]?[itemID]
    }

    func setDisclosureChoice(_ isExpanded: Bool, tabID: UUID, itemID: UUID) {
        disclosureChoices[tabID, default: [:]][itemID] = isExpanded
    }

    func clearDisclosureChoices(for tabID: UUID) {
        disclosureChoices.removeValue(forKey: tabID)
    }

    func update(_ snapshot: AgentTranscriptUISnapshot) {
        guard self.snapshot != snapshot else {
            #if DEBUG
                AgentModePerfDiagnostics.recordStoreUpdate("transcript", published: false)
            #endif
            return
        }
        #if DEBUG
            AgentModePerfDiagnostics.recordStoreUpdate(
                "transcript",
                published: true,
                details: [
                    "tabID": AgentModePerfDiagnostics.shortID(snapshot.currentTabID),
                    "presentationRevision": String(snapshot.presentationRevision),
                    "visibleRows": String(snapshot.presentation.visibleRows.count),
                    "workingRows": String(snapshot.presentation.workingRows.count),
                    "runtimeFooters": String(snapshot.runtimeFooterByItemID.count),
                    "liveBash": String(snapshot.activeBashLiveExecutionByItemID.count),
                    "archivedBlocks": String(snapshot.archivedBlocks.count)
                ]
            )
        #endif
        self.snapshot = snapshot
    }
}
