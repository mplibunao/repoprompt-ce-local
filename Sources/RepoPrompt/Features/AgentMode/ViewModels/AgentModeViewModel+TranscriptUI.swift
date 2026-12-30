import Foundation

@MainActor
extension AgentModeViewModel {
    func makeTranscriptUISnapshot() -> AgentTranscriptUISnapshot {
        let tabID = currentTabID
        let session = activeSession
        let presentation = scopedActiveTranscriptPresentation(for: tabID)
        return AgentTranscriptUISnapshot(
            currentTabID: tabID,
            presentation: presentation,
            panePresentation: transcriptPanePresentation(published: presentation),
            isHydrated: isActiveTranscriptPresentationHydrated(for: tabID),
            presentationRevision: activeTranscriptPresentationRevision(for: tabID),
            followBindingState: activeTranscriptFollowBindingState,
            activeSessionLoadInProgressTabID: activeSessionLoadInProgressTabID,
            activeBashLiveExecutionByItemID: activeBashLiveExecutionByItemID,
            runtimeFooterByItemID: agentMessageRuntimeFooters(for: tabID),
            fallbackFollowArmingState: session?.transcriptAutoFollowArmingState ?? .armed,
            archivedBlocks: session?.archivedTranscriptSnapshot.blocks ?? []
        )
    }

    func syncTranscriptUIState() {
        let snapshot = makeTranscriptUISnapshot()
        #if DEBUG
            logTranscriptPaneChange(from: ui.transcript.snapshot, to: snapshot)
        #endif
        ui.transcript.update(snapshot)
    }

    /// Decides what the pane shows by checking rules in order and taking the first match. Published
    /// rows are checked first, so a streaming update costs two emptiness checks.
    ///
    /// A failed load of the tab's saved chat takes precedence over its items. An unloaded session's
    /// rows are never published, so they can't hide the explanation and the Retry button either.
    /// The loading marker and a running binding transition take precedence over the failure,
    /// because a load or relink that replaces it is under way.
    ///
    /// `bindingsHydrated` doesn't decide the pane: it's false when a blank chat gets its first link,
    /// which isn't a load. Neither does `persistedLoadTask`. The activation that started a load
    /// clears it, and an activation that joined the load can publish before that one runs. A pane
    /// that waited for the handle could stay on `restoring` with nothing loading.
    private func transcriptPanePresentation(
        published presentation: AgentTranscriptPresentationSnapshot
    ) -> AgentTranscriptPanePresentation {
        if !presentation.visibleRows.isEmpty || presentation.archivedHistoryState.hasArchivedHistory {
            return .transcript
        }
        guard let tabID = transcriptPaneTabID else { return .welcome }
        let isMarkedLoading = activeSessionLoadInProgressTabID == tabID
        guard let session = sessions[tabID] else {
            // A session that doesn't exist yet hasn't loaded, so only the tab's own link decides.
            // The sidebar index's guess (`boundSessionID`) doesn't count: a tab it names may never
            // have had a chat.
            if let linkedSessionID = explicitActiveSessionID(for: tabID) {
                // "+" installs the new chat's link before it registers the session, and that chat
                // has no file to load.
                return sessionIDsBeingCreated.contains(linkedSessionID) ? .welcome : .restoring
            }
            // While a workspace switch is deferred, the workspace manager doesn't know the
            // incoming tab yet and can't report its link. The loading marker says it's opening.
            return isMarkedLoading && workspaceManager?.composeTab(with: tabID) == nil ? .restoring : .welcome
        }
        guard session.activeAgentSessionID != nil else { return .welcome }
        if isMarkedLoading || session.bindingTransitionInProgress {
            return .restoring
        }
        if let use = session.chatInOtherWindow {
            // What was typed while the chat was loading stays in sight.
            return .inOtherWindow(use, showsMessageBox: session.unsentMessage?.hasContent == true)
        }
        if session.hasCurrentRestorationFailure {
            return .unavailable
        }
        if session.hasLoadedPersistedState, !session.items.isEmpty || !session.transcript.turns.isEmpty {
            // The rows exist and the next publication for the current tab shows them, as after
            // installing a first link cleared the published rows. A tab that isn't current isn't
            // published until it's selected, and it shows the loading state until then.
            return tabID == currentTabID ? .transcript : .restoring
        }
        return session.hasLoadedPersistedState ? .welcome : .restoring
    }

    /// The tab the pane describes. A workspace switch can show the pane before it selects a tab,
    /// as after Exit. Until it does, the pane describes the tab the switch will select, picked the
    /// way `PromptViewModel.loadComposeTabsFromWorkspace` picks it.
    private var transcriptPaneTabID: UUID? {
        if let currentTabID {
            return currentTabID
        }
        guard let workspaceManager,
              workspaceManager.isSwitchingWorkspace || hasPendingWorkspaceSwitchDiscard,
              let workspace = workspaceManager.activeWorkspace
        else {
            return nil
        }
        return workspace.activeComposeTabID ?? workspace.composeTabs.first?.id
    }

    #if DEBUG
        /// Lets `restore_perf_metrics` show the order of panes beside the hydration and workspace
        /// switch events. It records what was published, not what was painted.
        private func logTranscriptPaneChange(from previous: AgentTranscriptUISnapshot, to next: AgentTranscriptUISnapshot) {
            guard previous.currentTabID != next.currentTabID || previous.panePresentation != next.panePresentation else {
                return
            }
            WorkspaceRestorePerfLog.event(
                "agentTranscript.pane",
                fields: [
                    "windowID": "\(windowID)",
                    "tabID": WorkspaceRestorePerfLog.shortID(next.currentTabID),
                    "pane": String(describing: next.panePresentation),
                    "visibleRows": "\(next.presentation.visibleRows.count)"
                ]
            )
        }
    #endif
}
