import Foundation
import MCP
import RepoPromptDomainRuntime

// MARK: - MCP Tool helpers (moved from MCPServerViewModel)

extension OracleViewModel {
    private static let iso8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    // MARK: - Model Selection

    struct SelectedModel {
        let model: AIModel
        let mcpControlInfo: String?
        let chatPresetID: UUID?
    }

    enum ModelSelectionResult {
        case single(SelectedModel)
        case group([String])

        func singleModel() throws -> SelectedModel {
            guard case let .single(model) = self else {
                throw ChatToolError.internalError("Expected a single Oracle")
            }
            return model
        }
    }

    enum OracleSendPackagingProvenance: Equatable {
        case direct
        case delegated(delegationID: UUID)
    }

    /// Immutable prompt-packaging inputs. These may be source-owned by a launching tab while
    /// `OracleSendTabContext` remains owned by the exact child conversation/session/run.
    struct OracleSendPackagingContext {
        let sourceTabID: UUID
        let sourceWorkspaceID: UUID?
        let sourceSelectionRevision: UInt64
        let sourceAgentSessionID: UUID?
        let sourceAgentRunID: UUID?
        let promptText: String
        let selection: StoredSelection
        let lookupContext: WorkspaceLookupContext?
        let reviewGitContext: FrozenPromptGitReviewContext
        let provenance: OracleSendPackagingProvenance

        init(
            sourceTabID: UUID,
            sourceWorkspaceID: UUID?,
            sourceSelectionRevision: UInt64,
            sourceAgentSessionID: UUID?,
            sourceAgentRunID: UUID?,
            promptText: String,
            selection: StoredSelection,
            lookupContext: WorkspaceLookupContext?,
            reviewGitContext: FrozenPromptGitReviewContext,
            provenance: OracleSendPackagingProvenance
        ) {
            self.sourceTabID = sourceTabID
            self.sourceWorkspaceID = sourceWorkspaceID
            self.sourceSelectionRevision = sourceSelectionRevision
            self.sourceAgentSessionID = sourceAgentSessionID
            self.sourceAgentRunID = sourceAgentRunID
            self.promptText = promptText
            self.selection = selection
            self.lookupContext = lookupContext
            self.reviewGitContext = reviewGitContext
            self.provenance = provenance
        }

        init(delegated context: DelegatedAgentRunOracleReviewContext) throws {
            if let reason = context.unavailableReason {
                throw reason
            }
            guard let source = context.capturedSource else {
                throw AgentRunOracleReviewUnavailableReason.sourceCaptureFailed(
                    "The immutable launch snapshot is unavailable."
                )
            }
            let artifactDelegation = SelectedGitArtifactDelegation(
                delegationID: source.delegationID,
                sourceWorkspaceID: source.workspaceID,
                sourceTabID: source.sourceTabID,
                sourceAgentSessionID: source.sourceAgentSessionID,
                sourceAgentRunID: source.sourceAgentRunID,
                targetWorkspaceID: context.target.workspaceID,
                targetTabID: context.target.tabID,
                targetAgentSessionID: context.target.agentSessionID,
                targetAgentRunID: context.targetRunID,
                exactSelectedArtifactPaths: Set(source.exactSelectedIdentities),
                targetBoundCheckouts: context.target.boundCheckouts
            )
            let delegatedReviewContext = FrozenPromptGitReviewContext(
                artifactCapability: source.reviewGitContext.artifactCapability?.delegated(artifactDelegation),
                artifactDelegationConsumer: SelectedGitArtifactDelegationConsumer(
                    workspaceID: context.target.workspaceID,
                    tabID: context.target.tabID,
                    agentSessionID: context.target.agentSessionID,
                    agentRunID: context.targetRunID,
                    boundCheckouts: context.target.boundCheckouts
                ),
                compareIntent: source.reviewGitContext.compareIntent,
                displayContext: source.reviewGitContext.displayContext
            )
            self.init(
                sourceTabID: source.sourceTabID,
                sourceWorkspaceID: source.workspaceID,
                sourceSelectionRevision: source.sourceSelectionRevision,
                sourceAgentSessionID: source.sourceAgentSessionID,
                sourceAgentRunID: source.sourceAgentRunID,
                promptText: source.promptText,
                selection: source.selection,
                lookupContext: source.lookupContext,
                reviewGitContext: delegatedReviewContext,
                provenance: .delegated(delegationID: source.delegationID)
            )
        }
    }

    struct OracleSendTabContext {
        /// Conversation ownership. Never substitute packaging source identity here.
        let tabID: UUID
        let workspaceID: UUID?
        let origin: OracleSendOrigin
        let agentModeSessionID: UUID?
        let agentModeRunID: UUID?
        let runIsCurrent: @MainActor () -> Bool
        let packaging: OracleSendPackagingContext

        init(
            tabID: UUID,
            workspaceID: UUID? = nil,
            origin: OracleSendOrigin = .compatibility,
            agentModeSessionID: UUID? = nil,
            agentModeRunID: UUID? = nil,
            runIsCurrent: @escaping @MainActor () -> Bool = { false },
            packaging: OracleSendPackagingContext
        ) {
            self.tabID = tabID
            self.workspaceID = workspaceID
            self.origin = origin
            self.agentModeSessionID = agentModeSessionID
            self.agentModeRunID = agentModeRunID
            self.runIsCurrent = runIsCurrent
            self.packaging = packaging
        }
    }

    private func oracleModelAvailabilityGuidance(for model: AIModel) -> String {
        switch model.providerType {
        case .claudeCode:
            if let descriptor = ClaudeCodeAIModelCatalog.compatibleBackendDescriptor(for: model) {
                return "Configure and enable \(descriptor.groupDisplayName) in Settings."
            }
            return "Connect Claude Code in Settings."
        default:
            return "Please check that the \(model.providerType.displayName) API key is configured in Settings."
        }
    }

    private func oracleModelAvailabilityGuidance(for presets: [ModelPreset]) -> String {
        if let claudeFamilyModel = presets.map(\.model).first(where: { $0.providerType == .claudeCode }) {
            return oracleModelAvailabilityGuidance(for: claudeFamilyModel)
        }
        return "Please check that the required API keys are configured in Settings."
    }

    /// Resolve a chat preset for the MCP mode even when the selected model preset
    /// does not map one explicitly. Ensures UI display and prompt building stay in sync.
    func resolveChatPreset(for mode: String, from mappings: ChatPresetMappings?) -> (id: UUID?, name: String?) {
        if let id = mappings?.presetID(for: mode),
           let preset = ChatPresetManager.shared.preset(with: id)
        {
            return (id, preset.name)
        }
        if let builtIn = findBuiltInPreset(for: mode) {
            return (builtIn.id, builtIn.name)
        }
        return (nil, nil)
    }

    /// A compatible preset chooses one model. Without presets, new conversations use the Agent Models roster.
    @MainActor
    func selectModel(
        modelParam: String?,
        mode rawMode: String,
        allPresets: [ModelPreset],
        promptVM: PromptViewModel,
        planningModelRawOverride: String? = nil,
        additionalOracleModels: [String] = []
    ) async throws -> ModelSelectionResult {
        func norm(_ s: String) -> String {
            s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let mode = norm(rawMode)
        guard ["chat", "plan", "review"].contains(mode) else {
            throw ChatToolError.invalidParams("Invalid mode: \(mode). Valid modes: chat, plan, review")
        }
        let modeLabel = mode.capitalized

        func strictPlanningModel() throws -> AIModel {
            let resolution = if let planningModelRawOverride {
                PromptViewModel.mcpOraclePlanningModelResolution(
                    rawValue: planningModelRawOverride,
                    isModelAvailable: { promptVM.mcpOracleIsProviderConfigured(for: $0) }
                )
            } else {
                promptVM.mcpOraclePlanningModelResolution()
            }
            if case let .configured(model) = resolution {
                return model
            }
            let message = PromptViewModel.mcpOraclePlanningModelErrorMessage(
                for: resolution,
                availabilityGuidance: { model in self.oracleModelAvailabilityGuidance(for: model) }
            ) ?? "MCP Oracle model is not configured."
            throw ChatToolError.invalidParams(message)
        }

        // Settings toggle: "Use Model Preset for MCP chat"
        let settingsStore = GlobalSettingsStore.shared
        let useModelPresets = settingsStore.mcpShowModelPresets()
        let temporarilyDisabled = settingsStore.mcpTemporarilyDisablePresets()

        // When presets are temporarily hidden by wizard, treat as empty
        // This ensures hiding presets behaves identically to having no presets
        let effectivePresets: [ModelPreset] = (useModelPresets && temporarilyDisabled) ? [] : allPresets
        let hasAnyModelPresets = !effectivePresets.isEmpty

        if !useModelPresets || !hasAnyModelPresets {
            func checkOverride(_ model: AIModel?) throws {
                guard let mp = modelParam, norm(mp) != "current_chat_model",
                      norm(mp) != model.map({ norm($0.displayName) }) else { return }
                if !useModelPresets, let model {
                    throw ChatToolError.invalidParams(
                        "Model '\(mp)' not allowed when presets are disabled. " +
                            "Pass 'current_chat_model' or '\(model.displayName)', or enable model presets."
                    )
                }
                throw ChatToolError.invalidParams(
                    "Model '\(mp)' not found. No model presets are defined. Pass 'current_chat_model' or the display name shown by oracle_utils op=models, or create presets and enable them in Settings."
                )
            }

            // A configured model can fail its own lane. Keep its ID until the lane resolves it.
            let raw = planningModelRawOverride ?? promptVM.planningModelName
            if !additionalOracleModels.isEmpty, !norm(raw).isEmpty {
                guard additionalOracleModels.count <= OracleRosterContract.maximumAdditionalCount else {
                    throw ChatToolError.invalidParams("Choose at most four additional Oracles.")
                }
                if modelParam != nil {
                    try checkOverride(AIModel.fromModelName(raw))
                }
                return .group([raw] + additionalOracleModels)
            }

            let model = try strictPlanningModel()
            try checkOverride(model)
            let preset = resolveChatPreset(for: mode, from: nil)
            let info = preset.name ?? "\(modeLabel) mode • MCP Oracle Model (\(model.displayName))"
            return .single(.init(model: model, mcpControlInfo: info, chatPresetID: preset.id))
        }

        let supporting: [ModelPreset] = effectivePresets.filteredForMode(mode)
        // The automatic pick below skips a preset whose effort is scoped to one chat. A caller can
        // still name it.
        var available: [ModelPreset] = []
        for p in supporting {
            if promptVM.isModelAvailable(p.model), !CodexModelSpecifier.isScopedToOneChat(modelRaw: p.model.rawValue) {
                available.append(p)
            }
        }

        // Explicit model request via param
        if let mp = modelParam {
            // Try to resolve a user-defined preset by id/name/fuzzy
            if let preset = try await findPreset(named: mp, in: effectivePresets) {
                try validateModeCompatibility(preset: preset, mode: mode, allPresets: effectivePresets)

                // Check if the preset's model is available (model presets are sacred)
                if !promptVM.isModelAvailable(preset.model) {
                    throw ChatToolError.invalidParams(
                        "Model preset '\(preset.name)' uses model '\(preset.model.displayName)' which is not available. " +
                            oracleModelAvailabilityGuidance(for: preset.model)
                    )
                }

                let modelName = preset.model.displayName
                let resolvedPreset = resolveChatPreset(for: mode, from: preset.chatPresetMappings)

                let info = resolvedPreset.name ?? "\(modeLabel) mode • \(preset.name) (\(modelName))"

                return .single(.init(model: preset.model, mcpControlInfo: info, chatPresetID: resolvedPreset.id))
            }

            // No preset match: do not allow sentinel fallback here since presets exist.
            throw buildModelNotFoundError(
                modelParam: mp,
                mode: mode,
                allPresets: effectivePresets,
                hasPresets: hasAnyModelPresets
            )
        }

        // No explicit model → pick first available compatible preset
        if let first = available.first {
            let modelName = first.model.displayName
            let resolvedPreset = resolveChatPreset(for: mode, from: first.chatPresetMappings)
            let info = resolvedPreset.name ?? "\(modeLabel) mode • Auto: \(first.name) (\(modelName))"

            return .single(.init(model: first.model, mcpControlInfo: info, chatPresetID: resolvedPreset.id))
        }

        // Hard line: user disabled this mode across presets
        if supporting.isEmpty {
            throw ChatToolError.invalidParams(
                "Mode '\(mode)' is disabled by your configured model presets. Choose a different mode, edit your presets to enable this mode, or disable 'Use Model Preset for MCP chat' in Settings."
            )
        }

        // Presets exist for this mode but none have available models - error instead of silent fallback
        // (model presets are sacred)
        let presetNames = supporting.map(\.name).joined(separator: ", ")
        throw ChatToolError.invalidParams(
            "None of your model presets for '\(mode)' mode are available. " +
                "Configured presets: \(presetNames). " +
                oracleModelAvailabilityGuidance(for: supporting)
        )
    }

    @MainActor
    func resolveMCPFollowUpModel(
        mode: String,
        primary: String,
        additional: [String]
    ) async throws -> ModelSelectionResult {
        try await selectModel(
            modelParam: nil,
            mode: mode,
            allPresets: ModelPresetsManager.shared.allPresets(),
            promptVM: promptViewModel,
            planningModelRawOverride: primary,
            additionalOracleModels: additional
        )
    }

    func headlessFollowUpModel(
        _ selection: ModelSelectionResult, mode: String
    ) async throws -> (model: AIModel, reduced: Bool) {
        switch selection {
        case let .single(selected):
            return (selected.model, false)
        case let .group(models):
            // A group has already ruled out presets. Validate its captured primary as a single send.
            let selected = try await selectModel(
                modelParam: nil, mode: mode, allPresets: [], promptVM: promptViewModel,
                planningModelRawOverride: models[0]
            ).singleModel()
            return (selected.model, true)
        }
    }

    /// Finds a built-in chat preset for the given mode
    @MainActor
    private func findBuiltInPreset(for mode: String) -> ChatPreset? {
        let manager = ChatPresetManager.shared
        switch mode.lowercased() {
        case "chat":
            return manager.defaultPreset(for: .chat)
                ?? manager.builtInPresets.first { $0.mode == .chat && $0.id != ChatPreset.BuiltIn.manual.id }
                ?? manager.builtInPresets.first { $0.mode == .chat }
        case "plan":
            return manager.defaultPreset(for: .plan)
                ?? manager.builtInPresets.first { $0.mode == .plan }
        case "review":
            return manager.defaultPreset(for: .review)
                ?? manager.builtInPresets.first { $0.mode == .review }
        default:
            return manager.defaultPreset(for: .chat)
                ?? manager.builtInPresets.first { $0.mode == .chat && $0.id != ChatPreset.BuiltIn.manual.id }
                ?? manager.builtInPresets.first { $0.mode == .chat }
        }
    }

    /// Finds a preset by name using various matching strategies
    @MainActor
    private func findPreset(named name: String, in presets: [ModelPreset]) async throws -> ModelPreset? {
        // Try by ID first
        if let presetId = UUID(uuidString: name),
           let preset = presets.first(where: { $0.id == presetId })
        {
            return preset
        }

        // Try exact name match (case-insensitive)
        if let preset = presets.first(where: { $0.name.lowercased() == name.lowercased() }) {
            return preset
        }

        // Try fuzzy matching
        let availableNames = presets.map(\.name)
        let closestName = await Task.detached(priority: .userInitiated) {
            ModelPreset.findBestMatch(name, among: availableNames)
        }.value

        if let closestName {
            print("[MCP] Fuzzy matched model '\(name)' to preset '\(closestName)'")
            return presets.first { $0.name == closestName }
        }

        return nil
    }

    /// Validates that a preset supports the requested mode
    private func validateModeCompatibility(
        preset: ModelPreset,
        mode: String,
        allPresets: [ModelPreset]
    ) throws {
        guard let supportedModes = preset.supportedModes else { return }

        let isSupported = switch mode {
        case "chat": supportedModes.chat
        case "plan": supportedModes.plan
        case "review": supportedModes.review
        default: true
        }

        guard isSupported else {
            // Build list of supported modes
            var supportedModesList: [String] = []
            if supportedModes.chat {
                supportedModesList.append("chat")
            }
            if supportedModes.plan {
                supportedModesList.append("plan")
            }
            if supportedModes.review {
                supportedModesList.append("review")
            }

            let supportedModesStr = supportedModesList.isEmpty ?
                "no modes" :
                supportedModesList.joined(separator: ", ")

            // Find alternatives
            let alternatives = allPresets.filteredForMode(mode).map(\.name)
            let alternativesNote = if alternatives.isEmpty {
                " No defined presets support '\(mode)' mode. Use `oracle_utils op=models` to view each preset's supported modes."
            } else {
                " Alternative presets for \(mode) mode: \(alternatives.joined(separator: ", "))"
            }

            throw ChatToolError.invalidParams(
                "Model preset '\(preset.name)' does not support '\(mode)' mode. " +
                    "This preset only supports: \(supportedModesStr)." +
                    alternativesNote +
                    " To fix: either use a supported mode (\(supportedModesStr)) or choose a different model."
            )
        }
    }

    /// Builds appropriate error message when model is not found
    private func buildModelNotFoundError(
        modelParam: String,
        mode: String,
        allPresets: [ModelPreset],
        hasPresets: Bool
    ) -> ChatToolError {
        if !hasPresets {
            return ChatToolError.invalidParams(
                "Model '\(modelParam)' not found. No model presets are defined. " +
                    "Pass 'current_chat_model' or the display name of the current/planning model (as shown by oracle_utils op=models), " +
                    "or create presets and enable them in Settings."
            )
        }
        let available = allPresets.map(\.name).joined(separator: ", ")
        return ChatToolError.invalidParams(
            "Model '\(modelParam)' not found. Available presets: \(available). " +
                "Choose a compatible preset (see oracle_utils op=models), or disable 'Use Model Preset for MCP Oracle' to use the current oracle model."
        )
    }

    /// Builds an array of `Value` objects representing chat history, ready for MCP JSON-RPC responses.
    private func buildMCPMessageLog(from parsedMessages: [AIChatMessage]) -> [Value] {
        var log: [Value] = []
        log.reserveCapacity(parsedMessages.count)

        for msg in parsedMessages {
            let role: String = msg.isUser ? "user" : "assistant"

            let baseText = msg.content

            let dict: [String: Value] = [
                "id": .string(msg.id.uuidString),
                "role": .string(role),
                "is_user": .bool(msg.isUser),
                "text": .string(baseText)
            ]
            log.append(.object(dict))
        }

        return log
    }

    /// Builds MCP log output from the currently displayed chat state.
    private func buildMCPMessageLog(includeDiffs: Bool = false, limit: Int? = nil) -> [Value] {
        let messagesToProcess = if let limit, limit > 0 {
            Array(messages.suffix(limit))
        } else {
            messages
        }
        _ = includeDiffs
        return buildMCPMessageLog(from: messagesToProcess)
    }

    /// Builds MCP log output from persisted `StoredMessage` values without switching UI state.
    private func buildMCPMessageLog(
        from storedMessages: [StoredMessage],
        includeDiffs: Bool = false,
        limit: Int? = nil
    ) async -> [Value] {
        let storedToProcess = if let limit, limit > 0 {
            Array(storedMessages.suffix(limit))
        } else {
            storedMessages
        }

        var parsedMessages: [AIChatMessage] = []
        parsedMessages.reserveCapacity(storedToProcess.count)
        for stored in storedToProcess {
            parsedMessages.append(Self.parseSingleRawMessage(stored))
        }
        _ = includeDiffs
        return buildMCPMessageLog(from: parsedMessages)
    }

    // MARK: - Session resolution helpers

    @MainActor
    func resolveSession(id raw: String?) -> ChatSession? {
        guard let raw, !raw.isEmpty else { return nil }

        // 1️⃣ Exact UUID
        if let uuid = UUID(uuidString: raw) {
            return sessions.first { $0.id == uuid }
        }
        // 2️⃣ shortID, unless two chats share it
        let matches = sessions.filter { $0.shortID == raw }
        return matches.count == 1 ? matches[0] : nil
    }

    static func oracleChatNotLoaded(_ id: String) -> ChatToolError {
        .internalError(
            "The saved Oracle chat '\(id)' could not be loaded. Its saved file has not been changed. Try again, or set new_chat: true to start a new chat."
        )
    }

    private static func oracleChatIDIsAmbiguous(_ id: String) -> ChatToolError {
        .invalidParams("Chat ID '\(id)' matches more than one chat in this tab, so nothing was read or sent. Use the chat's full ID. If you don't have it, start a new chat.")
    }

    private static func oracleChatSearchFailed(_ id: String) -> ChatToolError {
        .invalidParams("The saved chats could not be searched for chat ID '\(id)', so nothing was read or sent. Use the chat's full ID. If you don't have it, start a new chat.")
    }

    private static func oracleChatIsInAnotherRun(_ id: String) -> ChatToolError {
        .invalidParams("Chat '\(id)' now belongs to another run of this session, so nothing was read or sent. Omit chat_id and set new_chat: true for a new conversation, or pass this chat's ID to continue it.")
    }

    enum ExplicitContinuationLookup {
        case precheck
        case log
        case foregroundSend
        case backgroundSend
    }

    @MainActor
    private func resolveSessionForExplicitContinuation(
        id rawID: String,
        tabID: UUID?,
        lookup: ExplicitContinuationLookup
    ) async throws -> ChatSession? {
        let fullID = UUID(uuidString: rawID)
        let listed = sessions.filter { fullID == nil ? $0.shortID == rawID : $0.id == fullID }
        let inTab = listed.filter { Self.sessionBelongsToResolvedTab($0, tabID: tabID) }
        guard inTab.count <= 1 else { throw Self.oracleChatIDIsAmbiguous(rawID) }
        if fullID != nil, let chat = listed.first {
            return chat
        }
        // Another chat with the same short ID can be saved without being listed.
        guard let tabID,
              let candidate = workspaceManager.storedBindingCandidate(forContextID: tabID),
              let workspace = workspaceManager.workspaces.first(where: { $0.id == candidate.workspaceID }),
              let shownWorkspaceID = workspaceManager.activeWorkspaceID,
              shownWorkspaceID == workspace.id || lookup == .backgroundSend
        else {
            return inTab.first ?? listed.first
        }

        let generation = workspaceChatSessionLoadGeneration
        let binding = workspaceManager.activeChatSessionID(forTabID: tabID)
        let saved: ChatSessionLookupResult
        do {
            // For a listed chat, only the ID of the saved one counts. If its messages can't be read, its load says so.
            saved = try await chatData.findSessionResult(for: workspace, id: rawID, composeTabID: tabID, stub: !inTab.isEmpty)
        } catch where !inTab.isEmpty {
            print("Warning: Failed to search the saved Oracle chats: \(error)")
            throw Self.oracleChatSearchFailed(rawID)
        } catch {
            print("Warning: Failed to load the requested Oracle chat: \(error)")
            throw Self.oracleChatNotLoaded(rawID)
        }
        try Task.checkCancellation()
        let persisted: ChatSession?
        switch saved {
        case .notFound: persisted = nil
        case let .unique(chat): persisted = chat
        case .ambiguous: throw Self.oracleChatIDIsAmbiguous(rawID)
        }
        guard generation == workspaceChatSessionLoadGeneration, workspaceManager.activeWorkspaceID == shownWorkspaceID,
              workspaceManager.storedBindingCandidate(forContextID: tabID)?.workspaceID == workspace.id,
              lookup == .log || !inTab.isEmpty || workspaceManager.activeChatSessionID(forTabID: tabID) == binding,
              lookup != .foregroundSend || promptViewModel.activeComposeTabID == tabID
        else {
            throw ChatToolError.internalError("Chat context changed during lookup")
        }
        if let chat = inTab.first {
            guard persisted == nil || persisted?.id == chat.id else { throw Self.oracleChatIDIsAmbiguous(rawID) }
            return sessions.first { $0.id == chat.id }
        }
        guard let persisted else { return listed.first }
        guard oracleChatStillExists(persisted),
              shownWorkspaceID == workspace.id || persisted.oracleGroup == nil else { return nil }

        if let current = sessions.first(where: { $0.id == persisted.id }) {
            guard current.workspaceID == workspace.id, current.composeTabID == tabID,
                  current.fileURL == persisted.fileURL, current.shortID == persisted.shortID,
                  current.agentModeSessionID == persisted.agentModeSessionID,
                  current.agentModeRunID == persisted.agentModeRunID,
                  shownWorkspaceID == workspace.id || current.oracleGroup == nil else { return nil }
            return current
        }
        return persisted
    }

    /// The chat that a caller named. An agent gets the same refusal for a chat that isn't its own as for one that doesn't exist.
    @MainActor
    func namedOracleChat(
        _ id: String,
        tabID: UUID?,
        lookup: ExplicitContinuationLookup,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        runIsCurrent: @MainActor () -> Bool
    ) async throws -> ChatSession {
        try await requireNamedOracleChat(
            resolveSessionForExplicitContinuation(id: id, tabID: tabID, lookup: lookup), id: id, tabID: tabID,
            agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: runIsCurrent
        )
    }

    /// Checks `found` against the caller as both are now. A chat that is loaded needs this again, because its file can
    /// name a newer run, and the caller's run can end during the load.
    @MainActor
    private func requireNamedOracleChat(
        _ found: ChatSession?,
        id: String,
        tabID: UUID?,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        runIsCurrent: @MainActor () -> Bool
    ) throws -> ChatSession {
        let isOwn = found.map {
            Self.sessionMatchesOracleOwnerForExplicitContinuation(
                $0, agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: runIsCurrent()
            )
        } ?? false
        let isAgent = agentModeSessionID != nil || agentModeRunID != nil
        guard let found, isOwn || !isAgent else {
            throw ChatToolError.invalidParams("Chat with ID '\(id)' not found")
        }
        guard Self.sessionBelongsToResolvedTab(found, tabID: tabID) else {
            throw ChatToolError.invalidParams("Chat with ID '\(id)' belongs to a different tab")
        }
        guard isOwn else {
            throw ChatToolError.invalidParams("Chat with ID '\(id)' belongs to a different Agent Mode owner")
        }
        return found
    }

    /// The chat with the messages and the run of its file, or `nil` if it can't be loaded.
    @MainActor
    private func loadedOracleChat(_ chat: ChatSession) async throws -> ChatSession? {
        // A saved chat can be only listed while its messages are still in memory. A load would keep those, however old they are.
        let fresh = chat.isListStub && messagesSnapshot(for: chat.id).isEmpty ? chat : try await refreshedFromFile(chat)
        return fresh.isListStub ? await ensureSessionLoadedForBackground(fresh) : fresh
    }

    /// Another window can have continued a chat that is loaded here. This brings in the messages and the run of its file.
    /// Unsaved changes and live messages stay. A file that can't be read is refused, because no answer could be saved to it.
    @MainActor
    private func refreshedFromFile(_ chat: ChatSession) async throws -> ChatSession {
        guard sessions.contains(where: { $0.id == chat.id }),
              let workspace = workspaceManager.activeWorkspace, workspace.id == chat.workspaceID, let url = chat.fileURL else { return chat }
        let file: ChatSession
        do {
            file = try await chatData.loadChatSession(id: chat.id, for: workspace, source: url)
        } catch {
            guard oracleChatStillExists(chat) else { return chat }
            throw Self.oracleChatNotLoaded(chat.shortID)
        }
        guard workspaceManager.activeWorkspaceID == workspace.id,
              let row = sessions.first(where: { $0.id == chat.id }), row.fileURL == url,
              let newer = try? row.fileRecord.merge(row, into: file, onlyDetails: true), newer.oracleGroup == row.oracleGroup,
              newer.composeTabID == row.composeTabID, newer.agentModeSessionID == row.agentModeSessionID
        else { throw ChatToolError.internalError("Oracle chat '\(chat.shortID)' changed while it was loading. Try again.") }
        if !isSessionStreaming(row.id), newer.messages != row.messages || newer.agentModeRunID != row.agentModeRunID {
            refreshOracleChat(newer)
        }
        // Unsaved changes or an answer in progress can put the refresh off. The chat's run is still the one in its file.
        if let index = sessions.firstIndex(where: { $0.id == chat.id }), sessions[index].agentModeRunID != newer.agentModeRunID {
            sessions[index].fileRecord.markRead(runID: newer.agentModeRunID)
            sessions[index].agentModeRunID = newer.agentModeRunID
        }
        return sessions.first { $0.id == chat.id } ?? row
    }

    @MainActor
    private func resolveBackgroundTabID(
        for session: ChatSession,
        fallbackTabID: UUID?
    ) async -> UUID? {
        if let tabID = session.composeTabID,
           workspaceManager.composeTab(with: tabID) != nil
        {
            return tabID
        }

        if let fallbackTabID,
           workspaceManager.composeTab(with: fallbackTabID) != nil
        {
            await assignSession(session.id, toTabID: fallbackTabID, setActiveForTab: false)
            return fallbackTabID
        }

        return await ensureTabForSession(session)
    }

    private enum ChatInspectionScope: String {
        case workspace
        case tab
    }

    @MainActor
    private func requestedChatInspectionScope(from args: [String: Value]) -> ChatInspectionScope {
        let rawScope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if rawScope == ChatInspectionScope.tab.rawValue {
            return .tab
        }
        let explicitContextID = (args["context_id"] ?? args["tab_id"])?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (explicitContextID?.isEmpty == false) ? .tab : .workspace
    }

    @MainActor
    private func resolvedInspectionTabID(from args: [String: Value]) throws -> UUID? {
        guard requestedChatInspectionScope(from: args) == .tab else { return nil }

        if let rawID = (args["context_id"] ?? args["tab_id"])?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawID.isEmpty
        {
            guard let tabID = UUID(uuidString: rawID) else {
                throw ChatToolError.invalidParams("context_id must be a valid UUID")
            }
            return tabID
        }

        return promptViewModel.activeComposeTabID
    }

    private func sessionNeedsInspectionLoad(_ session: ChatSession) -> Bool {
        session.isListStub || (session.messages.isEmpty && session.effectiveMessageCount > 0)
    }

    private func loadSessionForInspection(_ session: ChatSession) async throws -> ChatSession {
        guard sessionNeedsInspectionLoad(session) else { return session }
        guard let fileURL = session.fileURL else {
            throw ChatToolError.internalError("Chat session '\(session.shortID)' is missing its backing file")
        }
        do {
            guard let workspace = workspaceManager.workspaces.first(where: { $0.id == session.workspaceID }) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            return try await chatData.loadChatSession(id: session.id, for: workspace, source: fileURL)
        } catch {
            throw ChatToolError.internalError("Failed to load chat session '\(session.shortID)'")
        }
    }

    @MainActor
    private func resolveSessionForInspection(
        id rawID: String,
        workspace: WorkspaceModel,
        tabID: UUID?
    ) async throws -> ChatSession {
        if let loaded = resolveSession(id: rawID) {
            if let sessionWorkspaceID = loaded.workspaceID, sessionWorkspaceID != workspace.id {
                // Ignore stale in-memory sessions from other workspaces; fall through to disk lookup.
            } else {
                if let tabID, loaded.composeTabID != tabID {
                    throw ChatToolError.invalidParams("Chat with ID '\(rawID)' belongs to a different tab")
                }
                return try await loadSessionForInspection(loaded)
            }
        }

        if let persisted = try await chatData.findSession(for: workspace, id: rawID, composeTabID: tabID) {
            return persisted
        }

        throw ChatToolError.invalidParams("Chat with ID '\(rawID)' not found")
    }

    @MainActor
    private func mostRecentSessionForInspection(
        workspace: WorkspaceModel,
        tabID: UUID?
    ) async throws -> ChatSession {
        if let tabID {
            if let loaded = sessions(forTabID: tabID).sorted(by: { $0.savedAt > $1.savedAt }).first {
                return try await loadSessionForInspection(loaded)
            }
            if let persisted = try await chatData.mostRecentSession(for: workspace, composeTabID: tabID) {
                return persisted
            }
            throw ChatToolError.invalidParams("No chats found in the requested tab")
        }

        if let loaded = sessions.sorted(by: { $0.savedAt > $1.savedAt }).first {
            return try await loadSessionForInspection(loaded)
        }
        if let persisted = try await chatData.mostRecentSession(for: workspace, composeTabID: nil) {
            return persisted
        }
        throw ChatToolError.invalidParams("No chats found in the current workspace")
    }

    @MainActor
    func createSession(
        named name: String?,
        tabID: UUID? = nil,
        activateInUI: Bool = true,
        setActiveForTab: Bool = true,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        requireLiveBlank: Bool = false
    ) async throws -> ChatSession {
        let safeName = ChatSession.validatedName(name ?? "")
        let createdID = await startNewChatSession(
            name: safeName,
            tabID: tabID,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            activateInUI: activateInUI,
            setActiveForTab: setActiveForTab,
            requireLiveBlank: requireLiveBlank
        )

        guard let id = createdID ?? currentSessionID,
              let session = sessions.first(where: { $0.id == id })
        else {
            throw ChatToolError.internalError("Failed to create chat session")
        }
        return session
    }

    static func sessionBelongsToResolvedTab(_ session: ChatSession, tabID: UUID?) -> Bool {
        guard let tabID else { return true }
        return session.composeTabID == tabID
    }

    private static func sessionMatchesOracleOwner(
        _ session: ChatSession,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        allowUnownedLegacy: Bool
    ) -> Bool {
        if !allowUnownedLegacy {
            return session.agentModeSessionID == agentModeSessionID
                && session.agentModeRunID == agentModeRunID
        }
        guard agentModeSessionID != nil || agentModeRunID != nil else {
            return session.agentModeSessionID == nil && session.agentModeRunID == nil
        }

        let sessionIsUnowned = session.agentModeSessionID == nil && session.agentModeRunID == nil
        if sessionIsUnowned {
            return allowUnownedLegacy
        }

        if let agentModeSessionID {
            guard session.agentModeSessionID == agentModeSessionID else { return false }
            if let agentModeRunID {
                if let sessionRunID = session.agentModeRunID {
                    return sessionRunID == agentModeRunID
                }
                return allowUnownedLegacy
            }
            return true
        }

        if let agentModeRunID {
            if let sessionRunID = session.agentModeRunID {
                return sessionRunID == agentModeRunID
            }
            return allowUnownedLegacy && session.agentModeSessionID == nil
        }

        return true
    }

    /// An agent's current run may use every chat of its session. The session comes from the tab, so a run
    /// that isn't the session's current one may use only its own chats.
    static func sessionMatchesOracleOwnerForExplicitContinuation(
        _ session: ChatSession,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        runIsCurrent: Bool = false
    ) -> Bool {
        if runIsCurrent, let agentModeSessionID, session.agentModeSessionID == agentModeSessionID {
            return true
        }
        return sessionMatchesOracleOwner(
            session,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            allowUnownedLegacy: false
        )
    }

    private static func oracleOwnerRank(
        _ session: ChatSession,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        allowUnownedLegacy: Bool
    ) -> Int? {
        guard agentModeSessionID != nil || agentModeRunID != nil else { return 0 }

        let sessionIsUnowned = session.agentModeSessionID == nil && session.agentModeRunID == nil
        if let agentModeSessionID {
            guard session.agentModeSessionID == agentModeSessionID else {
                return (allowUnownedLegacy && sessionIsUnowned) ? 2 : nil
            }
            guard let agentModeRunID else { return 0 }
            if session.agentModeRunID == agentModeRunID {
                return 0
            }
            if session.agentModeRunID == nil, allowUnownedLegacy {
                return 1
            }
            return nil
        }

        if let agentModeRunID {
            if session.agentModeRunID == agentModeRunID {
                return 0
            }
            return (allowUnownedLegacy && sessionIsUnowned) ? 2 : nil
        }

        return 0
    }

    private static func strongestOracleOwnerBucket(
        _ sessions: [ChatSession],
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        allowUnownedLegacy: Bool
    ) -> [ChatSession] {
        let ranked = sessions.compactMap { session -> (session: ChatSession, rank: Int)? in
            guard let rank = oracleOwnerRank(
                session,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID,
                allowUnownedLegacy: allowUnownedLegacy
            ) else { return nil }
            return (session, rank)
        }
        guard let strongestRank = ranked.map(\.rank).min() else { return [] }
        return ranked
            .filter { $0.rank == strongestRank }
            .map(\.session)
            .sorted { $0.savedAt > $1.savedAt }
    }

    /// A continued chat belongs to the run that continues it, so that run's next question stays there.
    @MainActor
    func applyOracleOwnerIfNeeded(
        sessionID: UUID,
        tabID: UUID?,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?
    ) {
        guard agentModeSessionID != nil || agentModeRunID != nil, let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }

        var changed = false
        if let tabID, sessions[index].composeTabID == nil {
            sessions[index].composeTabID = tabID
            changed = true
        }
        if sessions[index].agentModeSessionID == nil, let agentModeSessionID {
            sessions[index].agentModeSessionID = agentModeSessionID
            changed = true
        }
        if let agentModeRunID, sessions[index].agentModeRunID != agentModeRunID {
            sessions[index].agentModeRunID = agentModeRunID
            changed = true
        }
        guard changed else { return }

        scheduleDetailsAutosave(for: sessions[index])
    }

    @MainActor
    func activateResolvedChatSession(
        _ session: ChatSession,
        resolvedTabID: UUID?,
        activateInUI: Bool
    ) async {
        if activateInUI {
            if currentSessionID == session.id, let resolvedTabID {
                // The window shows the chat already, but the tab's active chat can be another one.
                workspaceManager.setActiveChatSessionID(session.id, forTabID: resolvedTabID)
            } else {
                await switchToSession(session.id)
            }
            return
        }

        _ = await ensureSessionLoadedForBackground(session)
        let targetTabID = await resolveBackgroundTabID(
            for: session,
            fallbackTabID: resolvedTabID
        )
        if let targetTabID {
            workspaceManager.setActiveChatSessionID(session.id, forTabID: targetTabID)
        }
    }

    func oracleContinuation(
        _ idString: String?,
        tabID resolvedTabID: UUID?,
        activateInUI: Bool,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        runIsCurrent: @MainActor () -> Bool
    ) async throws -> ChatSession? {
        if let idString = idString?.trimmingCharacters(in: .whitespacesAndNewlines), !idString.isEmpty {
            return try await namedOracleChat(
                idString, tabID: resolvedTabID, lookup: activateInUI ? .foregroundSend : .backgroundSend,
                agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: runIsCurrent
            )
        }

        func eligible(_ session: ChatSession, allowUnownedLegacy: Bool = true) -> Bool {
            Self.sessionBelongsToResolvedTab(session, tabID: resolvedTabID) &&
                Self.sessionMatchesOracleOwner(
                    session,
                    agentModeSessionID: agentModeSessionID,
                    agentModeRunID: agentModeRunID,
                    allowUnownedLegacy: allowUnownedLegacy
                )
        }

        let hasOwner = agentModeSessionID != nil || agentModeRunID != nil
        func findCandidate(allowUnownedLegacy: Bool) -> ChatSession? {
            let scopedSessions: [ChatSession]
            let activeForTab: UUID?
            if let resolvedTabID {
                scopedSessions = sessions(forTabID: resolvedTabID)
                activeForTab = workspaceManager.activeChatSessionID(forTabID: resolvedTabID)
            } else {
                scopedSessions = sessions
                activeForTab = nil
            }

            let candidates: [ChatSession] = if hasOwner {
                Self.strongestOracleOwnerBucket(
                    scopedSessions.filter { Self.sessionBelongsToResolvedTab($0, tabID: resolvedTabID) },
                    agentModeSessionID: agentModeSessionID,
                    agentModeRunID: agentModeRunID,
                    allowUnownedLegacy: allowUnownedLegacy
                )
            } else {
                scopedSessions.filter { eligible($0, allowUnownedLegacy: allowUnownedLegacy) }
            }

            if let activeForTab,
               let activeCandidate = candidates.first(where: { $0.id == activeForTab })
            {
                return activeCandidate
            }
            if activateInUI,
               let currentSessionID,
               let currentCandidate = candidates.first(where: { $0.id == currentSessionID })
            {
                return currentCandidate
            }
            return candidates.sorted(by: { $0.savedAt > $1.savedAt }).first
        }

        return findCandidate(allowUnownedLegacy: !hasOwner)
    }

    /// Ensure the requested chat exists (or create one) and make it active.
    /// Defaults to resuming the most recent chat scoped to the resolved tab/owner.
    @discardableResult
    @MainActor
    func locateOrCreateChat(
        _ idString: String?,
        desiredName: String? = nil,
        forceNew: Bool = false,
        tabID: UUID? = nil,
        activateInUI: Bool = true,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        runIsCurrent: @MainActor () -> Bool = { false }
    ) async throws -> UUID {
        let resolvedTabID = tabID ?? promptViewModel.activeComposeTabID

        if forceNew {
            let new = try await createSession(
                named: desiredName,
                tabID: resolvedTabID,
                activateInUI: activateInUI,
                setActiveForTab: true,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID
            )
            return new.id
        }

        if let candidate = try await oracleContinuation(
            idString, tabID: resolvedTabID, activateInUI: activateInUI,
            agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: runIsCurrent
        ) {
            guard candidate.oracleGroup == nil else { throw Self.oracleGroupBusy }
            let namedID = idString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if candidate.isListStub {
                let activeTab = promptViewModel.activeComposeTabID
                let binding = resolvedTabID.flatMap { workspaceManager.activeChatSessionID(forTabID: $0) }
                guard try await loadedOracleChat(candidate) != nil else {
                    throw Self.oracleChatNotLoaded(candidate.shortID)
                }
                let tab = resolvedTabID.flatMap { workspaceManager.composeTab(with: $0) }
                guard !activateInUI || promptViewModel.activeComposeTabID == activeTab,
                      resolvedTabID == nil || (tab != nil && tab?.activeChatSessionID == binding)
                else {
                    throw ChatToolError.internalError("Chat context changed while loading '\(candidate.shortID)'")
                }
            } else if !sessions.contains(where: { $0.id == candidate.id }) {
                refreshOracleChat(candidate)
            } else {
                let activeTab = promptViewModel.activeComposeTabID
                _ = try await refreshedFromFile(candidate)
                guard !activateInUI || promptViewModel.activeComposeTabID == activeTab else {
                    throw ChatToolError.internalError("Chat context changed while loading '\(candidate.shortID)'")
                }
            }
            guard !MCPToolCallStop.isRequested else { throw CancellationError() }
            let row = sessions.first { $0.id == candidate.id } ?? candidate
            if !namedID.isEmpty {
                _ = try requireNamedOracleChat(
                    row, id: namedID, tabID: resolvedTabID,
                    agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: runIsCurrent
                )
            } else if row.agentModeSessionID != candidate.agentModeSessionID || row.agentModeRunID != candidate.agentModeRunID {
                throw Self.oracleChatIsInAnotherRun(candidate.shortID)
            }
            applyOracleOwnerIfNeeded(
                sessionID: candidate.id,
                tabID: resolvedTabID,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID
            )
            let loaded = sessions.first { $0.id == candidate.id } ?? candidate
            await activateResolvedChatSession(loaded, resolvedTabID: resolvedTabID, activateInUI: activateInUI)
            if let newName = desiredName,
               !newName.isEmpty,
               newName != candidate.name
            {
                renameSession(id: candidate.id, newName: ChatSession.validatedName(newName))
            }
            return candidate.id
        }

        let new = try await createSession(
            named: desiredName ?? "New Chat",
            tabID: resolvedTabID,
            activateInUI: activateInUI,
            setActiveForTab: true,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID
        )
        return new.id
    }

    static func oracleMode(_ args: [String: Value]) -> String {
        args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "chat"
    }

    func oracleQuestion(args: [String: Value], promptVM: PromptViewModel, tabContext: OracleSendTabContext?) throws -> String {
        if args["use_tab_prompt"]?.boolValue == true {
            let base = tabContext?.packaging.promptText ?? promptVM.promptText
            let message = base.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else {
                throw ChatToolError.invalidParams("Active tab prompt is empty (use_tab_prompt=true)")
            }
            return message
        }
        guard let rawMessage = args["message"]?.stringValue, !rawMessage.isEmpty else {
            throw ChatToolError.invalidParams("message cannot be empty")
        }
        return rawMessage
    }

    func shouldActivateOracleChat(_ context: OracleSendTabContext?) -> Bool {
        guard let tabID = context?.tabID else { return true }
        let active = workspaceManager.activeChatSessionID(forTabID: tabID)
            ?? currentSessionID.flatMap { id in
                sessions.first { $0.id == id && $0.composeTabID == tabID }?.id
            }
        return promptViewModel.activeComposeTabID == tabID && !isSessionStreaming(active)
    }

    /// Full implementation of the shared oracle send backend.
    @MainActor
    func tool_chatSend(
        args: [String: Value],
        promptVM: PromptViewModel,
        completionPolicy: OracleResponseCompletionPolicy,
        tabContext: OracleSendTabContext? = nil,
        lane: OracleLaneSend? = nil,
        selected: SelectedModel? = nil
    ) async throws
        -> [String: Value]
    {
        // ────────── 1. Validate & extract parameters ──────────
        let removedArgs = ["selected_paths", "git_scope", "git_base"].filter { args[$0] != nil }
        if !removedArgs.isEmpty {
            throw ChatToolError.invalidParams(
                "ask_oracle no longer accepts \(removedArgs.joined(separator: ", ")). Use manage_selection for selection and git tools for git context."
            )
        }

        let message = try oracleQuestion(args: args, promptVM: promptVM, tabContext: tabContext)
        let mode = Self.oracleMode(args)
        guard ["chat", "plan", "review"].contains(mode) else {
            throw ChatToolError.invalidParams("Invalid mode: \(mode). Valid modes: chat, plan, review")
        }
        let chatName = args["chat_name"]?.stringValue
        let chatIdIn = args["chat_id"]?.stringValue
        let newChat = args["new_chat"]?.boolValue ?? false
        let modelParam = args["model"]?.stringValue
        // Deprecated compatibility parameter: Oracle replies are text-only and no longer emit diffs.
        _ = args["include_diffs"]?.boolValue
        let selectionOverride = tabContext?.packaging.selection
        let lookupContextOverride = tabContext?.packaging.lookupContext
        let reviewGitContextOverride = tabContext?.packaging.reviewGitContext

        // ────────── 2. Handle model selection ──────────
        let modelSelection: SelectedModel = if let lane {
            .init(
                model: lane.model, mcpControlInfo: lane.model.displayName,
                chatPresetID: lane.chatPresetID
            )
        } else if let selected {
            selected
        } else {
            try await selectModel(
                modelParam: modelParam,
                mode: mode,
                allPresets: ModelPresetsManager.shared.allPresets(),
                promptVM: promptVM
            ).singleModel()
        }

        let selectedModel = modelSelection.model
        let mcpControlledModel = modelSelection.mcpControlInfo
        let overrideModelName = selectedModel.displayName
        let overrideChatPresetName: String? = {
            if let presetID = modelSelection.chatPresetID,
               let chatPreset = ChatPresetManager.shared.preset(with: presetID)
            {
                return chatPreset.name
            }
            // Fallback: map the requested mode to a built-in chat preset so the orange chip matches the active mode
            if let builtIn = findBuiltInPreset(for: mode) {
                return builtIn.name
            }
            return nil
        }()

        // ────────── 3. Resolve chat session ──────────
        let tabID = tabContext?.tabID ?? promptVM.activeComposeTabID
        let chatID: UUID
        if let lane {
            try Task.checkCancellation()
            chatID = lane.chatID
        } else {
            let shouldActivate = shouldActivateOracleChat(tabContext)
            chatID = try await locateOrCreateChat(
                chatIdIn,
                desiredName: chatName,
                forceNew: newChat,
                tabID: tabID,
                activateInUI: shouldActivate,
                agentModeSessionID: tabContext?.agentModeSessionID,
                agentModeRunID: tabContext?.agentModeRunID,
                runIsCurrent: tabContext?.runIsCurrent ?? { false }
            )
            guard !MCPToolCallStop.isRequested else { throw CancellationError() }
        }
        // A lane's question never counts as starting a chat. Its group's reply gives the hint once, for all of its lanes.
        let startsChat = lane == nil && chatIdIn == nil && !newChat && liveMessageCount(for: chatID) == 0
        pinSession(chatID)
        defer { unpinSession(chatID) }

        // Set MCP control info for the MCP-triggered session only
        if let mcpControlledModel {
            setMCPSessionUIState(
                MCPSessionUIState(
                    modelInfo: mcpControlledModel,
                    overrideModelName: overrideModelName,
                    overrideChatPresetName: overrideChatPresetName
                ),
                for: chatID
            )
        } else {
            clearMCPSessionUIState(for: chatID)
        }

        // ────────── 4. Determine mode ──────────
        let effectiveMode = PromptViewModel.PlanActMode(rawValue: mode.capitalized) ?? .chat

        // ────────── 5. Send user message & wait for completion ──────────
        // Pass the selected model, chat preset, and mode to sendMessage without affecting global state.
        let send = {
            await self.sendMessage(
                message,
                sessionID: chatID,
                overrideModel: selectedModel,
                overrideChatPresetID: modelSelection.chatPresetID,
                overrideMode: effectiveMode,
                gitInclusionOverride: nil,
                gitBaseOverride: nil,
                selectionOverride: selectionOverride,
                lookupContextOverride: lookupContextOverride,
                reviewGitContextOverride: reviewGitContextOverride,
                completionPolicy: completionPolicy,
                isOracleLane: lane != nil,
                onProgress: lane?.onProgress
            )
        }
        let queryId: UUID?
        #if DEBUG
            let trace = OracleReviewPackagingDiagnostics.makeTraceContext(
                tabContext: tabContext,
                observer: oracleReviewPackagingTraceObserverForTesting
            )
            queryId = await OracleReviewPackagingDiagnostics.withTrace(trace, operation: send)
        #else
            queryId = await send()
        #endif
        guard let queryId else {
            if !isSessionStreaming(chatID) {
                clearMCPSessionUIState(for: chatID)
            }
            if lane != nil {
                try Task.checkCancellation()
            } else if MCPToolCallStop.isRequested {
                throw CancellationError()
            }
            guard !lacksSavedMessages(chatID) else {
                throw Self.oracleChatNotLoaded(sessions.first { $0.id == chatID }?.shortID ?? chatID.uuidString)
            }
            throw OracleContextBuilderCompletionError.missingExactQuery
        }
        await lane?.onQueryStarted(queryId)
        let response: String
        do {
            response = try await waitForContextBuilderCompletion(queryId)
        } catch {
            // The turn outlives its call, so that a client that timed out or disconnected finds the
            // answer in the chat. A call that was stopped ends its turn too.
            if lane == nil, MCPToolCallStop.isRequested {
                await cancelStreaming(in: chatID, ifActiveQueryIs: queryId)
            }
            throw error
        }

        // ────────── 6. Build typed reply ──────────
        let replyObj = ChatSendReply(
            chatId: chatID,
            shortId: sessions.first(where: { $0.id == chatID })?.shortID ?? "",
            mode: mode,
            response: response,
            errors: nil
        )

        // Serialise to MCP Value → dictionary
        guard case let .object(dict) = replyObj.toMCPValue() else {
            throw ChatToolError.internalError("failed to encode reply")
        }
        return oracleReply(dict, tabID: tabID, tabContext: tabContext, startsChat: startsChat)
    }

    /// `startsChat` says that the question started a chat although the caller hadn't asked for a new one. A reply that then names
    /// an earlier chat uses up the run's only hint, so call this once for each reply.
    func oracleReply(
        _ fields: [String: Value], tabID: UUID?, tabContext: OracleSendTabContext?, startsChat: Bool
    ) -> [String: Value] {
        var dict = fields
        if let tabID {
            dict["context_id"] = .string(tabID.uuidString)
        }
        if let agentModeSessionID = tabContext?.agentModeSessionID {
            dict["agent_session_id"] = .string(agentModeSessionID.uuidString)
        }
        if let agentModeRunID = tabContext?.agentModeRunID {
            dict["agent_run_id"] = .string(agentModeRunID.uuidString)
        }
        if startsChat, let tabContext, tabContext.origin == .askOracle, let earlier = earlierOracleChatID(
            tabID: tabContext.tabID, workspaceID: tabContext.workspaceID ?? workspaceManager.activeWorkspaceID,
            agentModeSessionID: tabContext.agentModeSessionID, agentModeRunID: tabContext.agentModeRunID,
            runIsCurrent: tabContext.runIsCurrent
        ) {
            dict["follow_up_hint"] = .string(
                "This run started a new Oracle chat, which doesn't include your earlier conversation. You can continue your previous Oracle chat in this tab by setting `chat_id` to `\(earlier)`."
            )
        }
        return dict
    }

    /// Legacy entry point kept for compatibility with `MCPServerViewModel`.
    /// Delegates to the newer implementation that returns the enriched log.
    @MainActor
    func handleChatGetLogTool(chatIdRaw: String?) async throws -> [String: Value] {
        var args: [String: Value] = ["include_diffs": .bool(false)]
        if let chatIdRaw, !chatIdRaw.isEmpty {
            args["chat_id"] = .string(chatIdRaw)
        }
        return try await tool_chatGetLog(args: args)
    }

    /// Full implementation of **chat_get_log** MCP tool.
    /// Returns a richer, size-optimised message log.
    @MainActor
    func tool_chatGetLog(args: [String: Value]) async throws -> [String: Value] {
        let chatIdIn = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let includeDiffs = args["include_diffs"]?.boolValue ?? false
        let limit = args["limit"]?.intValue ?? 3 // Default to 3 messages

        guard let workspace = workspaceManager.activeWorkspace else {
            throw ChatToolError.invalidParams("No active workspace loaded")
        }

        let scope = requestedChatInspectionScope(from: args)
        let tabID = try resolvedInspectionTabID(from: args)
        if scope == .tab, tabID == nil {
            throw ChatToolError.invalidParams("scope=tab requires an active compose tab or an explicit context_id")
        }
        let normalizedChatID = (chatIdIn?.isEmpty == false) ? chatIdIn : nil
        let resolvedSession = if let normalizedChatID {
            try await resolveSessionForInspection(id: normalizedChatID, workspace: workspace, tabID: tabID)
        } else {
            try await mostRecentSessionForInspection(workspace: workspace, tabID: tabID)
        }

        let msgs = await buildMCPMessageLog(from: resolvedSession.messages, includeDiffs: includeDiffs, limit: limit)
        var result: [String: Value] = [
            "chat_id": .string(resolvedSession.shortID),
            "messages": .array(msgs),
            "scope": .string(scope.rawValue)
        ]
        if let resolvedTabID = tabID ?? resolvedSession.composeTabID {
            result["context_id"] = .string(resolvedTabID.uuidString)
        }

        return result
    }

    private static func preferredOracleLogSession(
        forTabID tabID: UUID,
        sessions: [ChatSession],
        activeSessionID: UUID?,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil
    ) -> ChatSession? {
        let tabSessions = sessions.filter { $0.composeTabID == tabID }
        let hasOwner = agentModeSessionID != nil || agentModeRunID != nil
        let sortedCandidates: [ChatSession] = if hasOwner {
            Self.strongestOracleOwnerBucket(
                tabSessions,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID,
                allowUnownedLegacy: false
            )
        } else {
            tabSessions.sorted(by: { $0.savedAt > $1.savedAt })
        }

        if let activeSessionID,
           let activeSession = sortedCandidates.first(where: { $0.id == activeSessionID }),
           activeSession.hasMessages
        {
            return activeSession
        }
        if let mostRecentNonEmpty = sortedCandidates
            .filter(\.hasMessages)
            .first
        {
            return mostRecentNonEmpty
        }
        return sortedCandidates.first
    }

    static func test_preferredOracleLogSession(
        forTabID tabID: UUID,
        sessions: [ChatSession],
        activeSessionID: UUID?,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil
    ) -> ChatSession? {
        preferredOracleLogSession(
            forTabID: tabID,
            sessions: sessions,
            activeSessionID: activeSessionID,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID
        )
    }

    /// Agent-mode helper for a stripped-down, tab-scoped Oracle chat log.
    /// Returns only role/text messages and never creates sessions.
    @MainActor
    func tool_oracleChatLog(
        args: [String: Value],
        tabID: UUID,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        runIsCurrent: @MainActor () -> Bool = { false }
    ) async throws -> [String: Value] {
        let chatIDIn = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedChatID = (chatIDIn?.isEmpty == false) ? chatIDIn : nil

        let limit: Int = {
            guard let rawLimit = args["limit"]?.intValue else { return 8 }
            return min(max(rawLimit, 1), 50)
        }()
        let includeUser = args["include_user"]?.boolValue ?? false

        let resolvedSession: ChatSession
        if let normalizedChatID {
            let found = try await namedOracleChat(
                normalizedChatID, tabID: tabID, lookup: .log,
                agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: runIsCurrent
            )
            guard let loaded = try await loadedOracleChat(found) else {
                throw Self.oracleChatNotLoaded(found.shortID)
            }
            resolvedSession = try requireNamedOracleChat(
                loaded, id: normalizedChatID, tabID: tabID,
                agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: runIsCurrent
            )
        } else {
            guard let preferredSession = Self.preferredOracleLogSession(
                forTabID: tabID,
                sessions: sessions,
                activeSessionID: workspaceManager.activeChatSessionID(forTabID: tabID),
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID
            ) else {
                let earlier = earlierOracleChatID(
                    tabID: tabID, workspaceID: workspaceManager.activeWorkspaceID,
                    agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: runIsCurrent
                )
                throw ChatToolError.invalidParams(earlier.map {
                    "This run has no Oracle chat yet, and you can read or continue your previous Oracle chat in this tab by setting `chat_id` to `\($0)`."
                } ?? "No chats found in the current tab")
            }
            guard let loaded = try await loadedOracleChat(preferredSession) else {
                throw Self.oracleChatNotLoaded(preferredSession.shortID)
            }
            guard loaded.agentModeSessionID == preferredSession.agentModeSessionID, loaded.agentModeRunID == preferredSession.agentModeRunID else {
                throw Self.oracleChatIsInAnotherRun(loaded.shortID)
            }
            resolvedSession = loaded
        }

        let maxCharsPerMessage = 8000
        func compactOracleLogText(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > maxCharsPerMessage else { return trimmed }
            let endIndex = trimmed.index(trimmed.startIndex, offsetBy: maxCharsPerMessage)
            return String(trimmed[..<endIndex]) + "\n… [truncated]"
        }

        let filteredMessages = resolvedSession.messages.filter { includeUser || !$0.isUser }
        let trimmedMessages = Array(filteredMessages.suffix(limit))
        let msgArray: [Value] = trimmedMessages.map { msg in
            .object([
                "role": .string(msg.isUser ? "user" : "assistant"),
                "text": .string(compactOracleLogText(msg.rawText))
            ])
        }

        var result: [String: Value] = [
            "action": .string("log"),
            "chat_id": .string(resolvedSession.shortID),
            "messages": .array(msgArray),
            "context_id": .string(tabID.uuidString)
        ]
        if let agentModeSessionID = resolvedSession.agentModeSessionID ?? agentModeSessionID {
            result["agent_session_id"] = .string(agentModeSessionID.uuidString)
        }
        if let agentModeRunID = resolvedSession.agentModeRunID ?? agentModeRunID {
            result["agent_run_id"] = .string(agentModeRunID.uuidString)
        }
        return result
    }

    /// Full implementation of **chat_list** MCP tool.
    @MainActor
    func tool_chatList(args: [String: Value]) async throws -> [String: Value] {
        let limit = args["limit"]?.intValue ?? 10

        // Get active workspace
        guard let workspace = workspaceManager.activeWorkspace else {
            return ["chats": .array([])]
        }

        let scope = requestedChatInspectionScope(from: args)
        let resolvedTabID = try resolvedInspectionTabID(from: args)
        if scope == .tab, resolvedTabID == nil {
            throw ChatToolError.invalidParams("scope=tab requires an active compose tab or an explicit context_id")
        }

        // Get recent sessions from ChatDataService
        let metadataList = try await chatData.recentSessions(
            for: workspace,
            limit: limit,
            composeTabID: resolvedTabID
        )

        let formatter = Self.iso8601Formatter

        // Convert to Value array - only expose short IDs
        let chatsArray = metadataList.map { meta -> Value in
            let activeForTab = meta.composeTabID.flatMap { workspaceManager.activeChatSessionID(forTabID: $0) } == meta.id
            var chatDict: [String: Value] = [
                "id": .string(meta.shortID), // Only expose short ID
                "name": .string(meta.name),
                "last_modified": .string(formatter.string(from: meta.lastModified)),
                "message_count": .int(meta.messageCount),
                "selected_files": .array(meta.selectedFilePaths.map { path in Value.string(path) }),
                "is_current": .bool(meta.id == currentSessionID),
                "is_active_for_tab": .bool(activeForTab)
            ]
            if let group = meta.oracleGroup, let index = group.members.firstIndex(where: { $0.chatID == meta.id }) {
                chatDict["oracle_group_id"] = .string(group.groupID.uuidString)
                chatDict["lane_index"] = .int(index)
                chatDict["oracle_count"] = .int(group.members.count)
                if let status = oracleLaneStatus(of: meta.id, in: group, saved: meta.oracleLaneOutcome) {
                    chatDict["lane_status"] = .string(status)
                }
            }
            if let tabID = meta.composeTabID {
                chatDict["context_id"] = .string(tabID.uuidString)
            }
            return .object(chatDict)
        }

        var result: [String: Value] = [
            "chats": .array(chatsArray),
            "scope": .string(scope.rawValue)
        ]
        if let resolvedTabID {
            result["context_id"] = .string(resolvedTabID.uuidString)
        }
        return result
    }

    // MARK: - Headless Generation (Plan & Question)

    /// Run a plan request without going through the normal sendMessage pipeline.
    /// - Parameters:
    ///   - useChatModelDirectly: If true, bypasses MCP preset resolution and uses the current chat model.
    ///                           Use this for UI-triggered requests (e.g., from discover view).
    ///   - onProgress: Optional callback invoked with accumulated text and reasoning during streaming.
    @MainActor
    func runHeadlessPlan(
        prompt: String,
        modelParam: String?,
        chatName: String?,
        tabID: UUID,
        selection: StoredSelection,
        useChatModelDirectly: Bool = false,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async throws -> ChatSendReply {
        try await runHeadless(
            prompt: prompt,
            modelParam: modelParam,
            chatName: chatName ?? "Plan",
            tabID: tabID,
            selection: selection,
            mode: .plan,
            useChatModelDirectly: useChatModelDirectly,
            onProgress: onProgress
        )
    }

    /// Run a question/chat request without going through the normal sendMessage pipeline.
    @MainActor
    func runHeadlessQuestion(
        prompt: String,
        modelParam: String?,
        chatName: String?,
        tabID: UUID,
        selection: StoredSelection,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async throws -> ChatSendReply {
        try await runHeadless(
            prompt: prompt,
            modelParam: modelParam,
            chatName: chatName ?? "Q&A",
            tabID: tabID,
            selection: selection,
            mode: .chat,
            onProgress: onProgress
        )
    }

    /// Run a review request without going through the normal sendMessage pipeline.
    @MainActor
    func runHeadlessReview(
        prompt: String,
        modelParam: String?,
        chatName: String?,
        tabID: UUID,
        selection: StoredSelection,
        gitScopeOverride: GitInclusion? = nil,
        reviewGitContext: FrozenPromptGitReviewContext? = nil,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async throws -> ChatSendReply {
        let frozenReviewGitContext = if let reviewGitContext {
            reviewGitContext
        } else {
            await promptViewModel.freezePromptGitReviewContext(tabID: tabID, base: "HEAD")
        }
        return try await runHeadless(
            prompt: prompt,
            modelParam: modelParam,
            chatName: chatName ?? "Review",
            tabID: tabID,
            selection: selection,
            mode: .review,
            gitScopeOverride: gitScopeOverride,
            reviewGitContext: frozenReviewGitContext,
            onProgress: onProgress
        )
    }

    /// Internal: run a headless request (plan or chat) via AIQueriesService.
    /// - Builds an AIMessage from a frozen tab snapshot
    /// - Streams via AIQueriesService without touching `messages` or `isAIResponseInProgress`
    /// - Creates a `ChatSession` with the resulting user+assistant messages
    /// - Returns a `ChatSendReply` suitable for MCP or UI callers
    @MainActor
    func runHeadless(
        prompt: String,
        modelParam: String?,
        chatName: String,
        tabID: UUID,
        selection: StoredSelection,
        mode: HeadlessMode,
        useChatModelDirectly: Bool = false,
        gitScopeOverride: GitInclusion? = nil,
        reviewGitContext: FrozenPromptGitReviewContext = .automaticOnly(),
        workspaceID: UUID? = nil,
        lookupContext: WorkspaceLookupContext? = nil,
        resolvedModel: AIModel? = nil,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        completionPolicy: OracleResponseCompletionPolicy = .interactive,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async throws -> ChatSendReply {
        // Check cancellation at entry
        try Task.checkCancellation()

        let activationLease: WorkspaceActivityCoordinator.ActivationLease?
        if let workspaceID {
            guard let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceID }) else {
                throw ChatToolError.notFound("The target workspace is unavailable.")
            }
            guard workspace.consolidatedIntoWorkspaceID == nil,
                  !workspaceManager.pendingConsolidatedRestoreIDs.contains(workspaceID)
            else {
                throw ChatToolError(
                    code: .conflict,
                    message: "The target workspace is being consolidated or restored.",
                    details: ["workspace_id": workspaceID.uuidString]
                )
            }
            guard let lease = workspaceManager.workspaceActivityCoordinator.beginActivation(
                workspaceID: workspaceID
            ) else {
                throw ChatToolError(
                    code: .conflict,
                    message: "The target workspace is being consolidated.",
                    details: ["workspace_id": workspaceID.uuidString]
                )
            }
            activationLease = lease
        } else {
            activationLease = nil
        }
        defer {
            if let activationLease {
                workspaceManager.workspaceActivityCoordinator.endActivation(activationLease)
            }
        }

        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            throw ChatToolError.invalidParams("Prompt cannot be empty")
        }

        // 1) Resolve model
        let model: AIModel
        let chatPresetID: UUID?

        if let resolvedModel {
            model = resolvedModel
            chatPresetID = nil
        } else if useChatModelDirectly {
            // UI-triggered: use the current chat model directly, bypassing MCP preset logic
            model = promptViewModel.preferredAIModel
            chatPresetID = nil
        } else {
            // MCP-triggered: use preset resolution logic
            let presetsManager = ModelPresetsManager.shared
            let allPresets = presetsManager.allPresets()

            try Task.checkCancellation()

            let modelSelection = try await selectModel(
                modelParam: modelParam,
                mode: mode.mcpModeName,
                allPresets: allPresets,
                promptVM: promptViewModel
            ).singleModel()
            model = modelSelection.model
            chatPresetID = modelSelection.chatPresetID
        }

        // 2) Build snapshot
        let snapshot = HeadlessContextSnapshot(
            workspaceID: workspaceID,
            tabID: tabID,
            promptText: trimmedPrompt,
            selection: selection,
            lookupContext: lookupContext,
            reviewGitContext: reviewGitContext,
            finalReviewAuthorization: finalReviewAuthorization
        )

        try Task.checkCancellation()

        // 3) Build AIMessage from snapshot
        let aiMessage = try await promptViewModel.buildHeadlessAIMessage(
            from: snapshot,
            mode: mode,
            gitScopeOverride: gitScopeOverride
        )

        try Task.checkCancellation()

        // 4) Execute provider streaming without touching OracleViewModel.messages.
        let runtimeOutput = try await headlessRuntime.execute(
            message: aiMessage,
            model: model,
            tabID: tabID,
            completionPolicy: completionPolicy,
            onProgress: onProgress
        )
        var didScheduleProviderCleanup = false
        defer {
            if !didScheduleProviderCleanup {
                Task {
                    await self.headlessRuntime.cleanup(
                        runtimeOutput.providerCleanupHandle,
                        model: model
                    )
                }
            }
        }

        let trimmedResponse = runtimeOutput.text
        let finalTokenInfo = runtimeOutput.tokenInfo
        let providerCleanupHandle = runtimeOutput.providerCleanupHandle

        // 5) Create persisted ChatSession
        let (session, shortID) = try await createSessionFromHeadlessRun(
            prompt: trimmedPrompt,
            response: trimmedResponse,
            model: model,
            tokenInfo: finalTokenInfo,
            selection: selection,
            chatName: chatName,
            chatPresetID: chatPresetID,
            tabID: tabID,
            workspaceID: workspaceID,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID
        )

        didScheduleProviderCleanup = true
        Task { await headlessRuntime.cleanup(providerCleanupHandle, model: model) }

        // 6) Return ChatSendReply
        return ChatSendReply(
            chatId: session.id,
            shortId: shortID,
            mode: mode.mcpModeName,
            response: trimmedResponse,
            errors: runtimeOutput.timeout.map { [$0.errorMessage] }
        )
    }

    /// Helper: persist a new ChatSession from a headless run without
    /// mutating the current chat stream (no changes to `messages` or `currentSessionID`).
    @MainActor
    func createSessionFromHeadlessRun(
        prompt: String,
        response: String,
        model: AIModel,
        tokenInfo: ChatTokenInfo,
        selection: StoredSelection,
        chatName: String?,
        chatPresetID: UUID?,
        tabID: UUID,
        workspaceID: UUID? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        setActiveForTab: Bool = false
    ) async throws -> (session: ChatSession, shortID: String) {
        let workspace: WorkspaceModel? = if let workspaceID {
            workspaceManager.workspaces.first(where: { $0.id == workspaceID })
        } else {
            workspaceManager.activeWorkspace
        }
        guard let workspace else {
            throw ChatSessionError.invalidFilename("The target workspace for this plan chat is unavailable.")
        }
        guard workspace.consolidatedIntoWorkspaceID == nil,
              !workspaceManager.pendingConsolidatedRestoreIDs.contains(workspace.id)
        else {
            throw ChatToolError(
                code: .conflict,
                message: "The target workspace is being consolidated or restored.",
                details: ["workspace_id": workspace.id.uuidString]
            )
        }

        // 1) Build StoredMessage entries
        let now = Date()
        let allowedPaths = selection.selectedPaths

        let userMsg = StoredMessage(
            id: UUID(),
            isUser: true,
            rawText: prompt,
            timestamp: now,
            sequenceIndex: 0,
            allowedFilePaths: allowedPaths,
            promptTokens: nil,
            completionTokens: nil,
            cost: nil,
            modelName: nil
        )

        let aiMsg = StoredMessage(
            id: UUID(),
            isUser: false,
            rawText: response,
            timestamp: now,
            sequenceIndex: 1,
            allowedFilePaths: allowedPaths,
            promptTokens: tokenInfo.promptTokens,
            completionTokens: tokenInfo.completionTokens,
            cost: tokenInfo.cost,
            modelName: model.rawValue
        )

        // 2) Create a ChatSession object (in-memory)
        let resolvedName = ChatSession.validatedName(
            chatName ?? "Plan – \(workspace.name)"
        )

        var session = ChatSession(
            workspaceID: workspace.id,
            composeTabID: tabID,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            name: resolvedName,
            messages: [userMsg, aiMsg],
            selectedFilePaths: allowedPaths,
            selectedPromptIDs: workspace.id == workspaceManager.activeWorkspaceID
                ? Array(promptViewModel.selectedPromptIDsForChat)
                : [],
            preferredAIModel: model.rawValue,
            selectedChatPresetID: chatPresetID
        )

        if setActiveForTab {
            if workspaceID != nil {
                workspaceManager.setActiveChatSessionID(
                    session.id,
                    for: WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tabID)
                )
            } else {
                workspaceManager.setActiveChatSessionID(session.id, forTabID: tabID)
            }
        }

        // 3) Persist to disk via ChatDataService
        let fileURL = try await autosaveSession(session)
        session.fileURL = fileURL

        // 4) Register in-memory but DO NOT disturb the live session/stream
        if workspace.id == workspaceManager.activeWorkspaceID {
            sessions.append(session)
        }

        return (session, session.shortID)
    }
}
