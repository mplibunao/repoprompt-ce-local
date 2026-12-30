import Foundation

@MainActor
extension AgentModeViewModel {
    func toggleAutoEdit() {
        setAutoEditEnabled(!autoEditEnabled)
    }

    func setAutoEditEnabled(_ enabled: Bool) {
        guard let tabID = currentTabID else {
            ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(enabled)
            autoEditEnabled = enabled
            refreshAutoEditPermissionGuidanceForActiveSession()
            syncAllActiveUIState()
            return
        }
        // Recorded here, where the user made the switch. The approval store also changes when MCP
        // control turns Auto Edit on for its run, and a load must not keep that value. The load
        // applies the choice and saves it. Marked changed, so archiving the chat waits for its load.
        let session = session(for: tabID)
        if !session.canBeSaved {
            session.autoEditChoiceWhileUnloaded = enabled
            session.isDirty = true
        } else if session.mcpControlContext == nil {
            // Another window can take the chat before the store has answered.
            session.autoEditEnabled = enabled
            session.isDirty = true
            scheduleSave(for: tabID)
        }
        let scope = applyEditsScope(for: tabID)
        Task { [applyEditsApprovalStore] in
            await applyEditsApprovalStore.setAutoEditEnabled(
                enabled,
                for: scope,
                updateGlobalDefault: true
            )
        }
    }

    static func autoEditPermissionGuidance(
        agent: AgentProviderKind,
        autoEditEnabled: Bool,
        codexPermissionLevel: CodexAgentToolPreferences.PermissionLevel,
        claudePermissionLevel: ClaudeAgentToolPreferences.PermissionLevel,
        claudeBashToolEnabled: Bool
    ) -> AutoEditPermissionGuidance? {
        guard autoEditEnabled == false else { return nil }

        if agent == .codexExec {
            guard codexPermissionLevel != .readOnly else { return nil }
            return AutoEditPermissionGuidance(
                provider: .codex,
                message: "Codex sandbox allows file edits — set Read Only",
                actionTitle: "Set Read Only",
                action: .setCodexReadOnly
            )
        }

        if agent.usesClaudeTooling {
            guard claudePermissionLevel != .requireApproval else { return nil }
            return AutoEditPermissionGuidance(
                provider: .claude,
                message: "Claude sandbox allows file edits — set Require Approval",
                actionTitle: "Set Require Approval",
                action: .setClaudeRequireApproval
            )
        }

        return nil
    }

    @discardableResult
    func refreshAutoEditPermissionGuidanceForActiveSession(syncUI: Bool = true) -> Bool {
        guard let activeSession else {
            guard autoEditPermissionGuidance != nil else { return false }
            autoEditPermissionGuidance = nil
            if syncUI {
                syncStatusPillsUIState()
            }
            return true
        }
        let nextGuidance = providerBindingService.autoEditGuidance(for: activeSession)
        if activeSession.runState.isActive,
           activeSession.autoEditEnabled == false,
           autoEditPermissionGuidance != nil,
           nextGuidance == nil
        {
            return false
        }
        guard autoEditPermissionGuidance != nextGuidance else { return false }
        autoEditPermissionGuidance = nextGuidance
        if syncUI {
            syncStatusPillsUIState()
        }
        return true
    }

    func applyAutoEditPermissionGuidanceAction() {
        guard let guidance = autoEditPermissionGuidance else { return }
        let providerID = providerBindingService.applyAutoEditGuidanceAction(guidance.action)
        providerPreferenceDidChange(providerID, bumpProviderBindingRevision: false)
        refreshAutoEditPermissionGuidanceForActiveSession()
    }

    func setProviderPermissionLevel(_ id: AgentProviderPermissionLevelID) {
        let providerID = providerBindingService.setPermissionLevel(id)
        providerPreferenceDidChange(providerID, bumpProviderBindingRevision: false)
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        providerBindingService.applyCodexToolSettingMutation(mutation)
        providerPreferenceDidChange(.codex, bumpProviderBindingRevision: false)
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        providerBindingService.applyClaudeToolSettingMutation(mutation)
        providerPreferenceDidChange(.claude, bumpProviderBindingRevision: false)
    }

    /// Sets the effort of the chat on screen, as part of its model ID. New chats on the model start
    /// with it, and other chats keep theirs. An MCP-controlled tab keeps the ID its controller chose;
    /// activation sets the control context before the tab joins `mcpControlledTabIDs`, so both are
    /// checked.
    func setClaudeEffortLevel(_ level: ClaudeCodeEffortLevel) {
        if let session = activeSession, session.selectedAgent.usesClaudeTooling {
            providerBindingService.setClaudeEffortLevel(
                level,
                forModelRaw: session.selectedModelRaw,
                agentKind: session.selectedAgent
            )
            if session.mcpControlContext == nil, !isMCPControlled(tabID: session.tabID) {
                let base = ClaudeModelSpecifier(raw: session.selectedModelRaw).modelRawWithoutEffort
                let picked = ClaudeModelSpecifier.encodedRaw(baseModelRaw: base, effort: level)
                // A click on the effort that is shown is a pick too. An older chat's file can still lack it.
                if picked == session.selectedModelRaw, session.canBeSaved, session.persistedSourceFileURL != nil, session.savedModelRaw != picked {
                    savePick(in: session)
                }
                selectModel(rawModel: picked)
            }
        } else {
            providerBindingService.setClaudeEffortLevel(level)
        }
        providerPreferenceDidChange(.claude, bumpProviderBindingRevision: false)
    }

    func providerPreferenceDidChange(
        _ providerID: AgentProviderBindingID,
        bumpProviderBindingRevision: Bool = true
    ) {
        if bumpProviderBindingRevision {
            providerBindingService.bumpRevision(for: providerID)
        }
        providerBindingService.providerPreferenceChanged(
            providerID: providerID,
            sessions: Array(sessions.values),
            currentTabID: currentTabID,
            codexCoordinator: codexCoordinator,
            scheduleSave: { [weak self] tabID in
                self?.scheduleSave(for: tabID)
            },
            updateActiveBindings: { [weak self] session in
                self?.updateBindingsFromSession(session)
            },
            refreshGuidance: { [weak self] in
                self?.refreshAutoEditPermissionGuidanceForActiveSession()
            }
        )
        syncAllActiveUIState()
    }
}
