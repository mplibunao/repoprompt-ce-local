import Foundation
import MCP
import RepoPromptDomainRuntime

@MainActor
struct MCPOracleToolService {
    typealias RequestMetadata = MCPServerViewModel.RequestMetadata
    typealias ResolvedTabContextSnapshot = MCPServerViewModel.ResolvedTabContextSnapshot
    typealias TabContextSnapshot = MCPServerViewModel.TabContextSnapshot
    typealias ChatSendOperation = @Sendable () async throws -> [String: Value]
    typealias SendChat = @MainActor @Sendable (
        _ args: [String: Value],
        _ promptVM: PromptViewModel,
        _ tabContext: OracleViewModel.OracleSendTabContext?,
        _ completionPolicy: OracleResponseCompletionPolicy
    ) async throws -> [String: Value]
    typealias ExportOracleResponse = @MainActor @Sendable (OracleExportRequest) async throws -> OracleExportFile
    typealias StabilizedVirtualContext = @MainActor @Sendable (
        _ context: TabContextSnapshot
    ) async -> TabContextSnapshot
    typealias ResolveDelegatedReviewPackaging = @MainActor @Sendable (
        _ conversationTabID: UUID,
        _ conversationWorkspaceID: UUID?,
        _ conversationAgentSessionID: UUID?,
        _ conversationAgentRunID: UUID?
    ) async throws -> OracleViewModel.OracleSendPackagingContext?

    let askOracleToolName: String
    let oracleSendToolName: String
    let oracleChatLogToolName: String
    let promptVM: PromptViewModel
    let oracleVM: OracleViewModel
    let captureRequestMetadata: () async -> RequestMetadata
    let resolveTabContextSnapshot: (RequestMetadata) throws -> ResolvedTabContextSnapshot
    let requireCurrentTabContext: (String) async throws -> TabContextSnapshot
    let stabilizedVirtualContext: StabilizedVirtualContext
    let resolveDelegatedReviewPackaging: ResolveDelegatedReviewPackaging
    let rebindChatSessionIfNeeded: (_ metadata: RequestMetadata, _ chatIDString: String, _ startsNewChat: Bool) throws -> Void
    let resolveTabIDForAgentMode: (_ args: [String: Value], _ connectionID: UUID?) async throws -> UUID
    let requireTargetWindow: () throws -> WindowState
    let rawExplicitTabID: (_ args: [String: Value]) -> String?
    let sendStageProgress: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String) async -> Void
    let withHeartbeat: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String, _ operation: @escaping ChatSendOperation) async throws -> [String: Value]
    let sendChat: SendChat
    let exportOracleResponse: ExportOracleResponse

    func executeOracleUtils(args: [String: Value]) async throws -> Value {
        let op = (args["op"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !op.isEmpty else {
            throw MCPError.invalidParams("oracle_utils requires an 'op' parameter.")
        }
        var forwarded = args
        forwarded.removeValue(forKey: "op")

        switch op {
        case "models":
            return try await executeOracleModelsUtility()
        case "sessions":
            return try await executeLiveOracleSessions(args: forwarded)
        default:
            throw MCPError.invalidParams("Unsupported oracle_utils op '\(op)'. Use models or sessions.")
        }
    }

    func executeOracleChatLog(args: [String: Value]) async throws -> Value {
        guard let connectionID = ServerNetworkManager.currentConnectionID else {
            throw MCPError.invalidParams("oracle_chat_log requires an active MCP connection")
        }

        let allowedArgs: Set = ["chat_id", "limit", "include_user"]
        let unsupported = args.keys
            .filter { !$0.hasPrefix("_") && !allowedArgs.contains($0) }
            .sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams(
                "oracle_chat_log only accepts: chat_id, limit, include_user. Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }

        if let limitValue = args["limit"], limitValue.intValue == nil {
            throw MCPError.invalidParams("limit must be an integer")
        }
        if let includeUserValue = args["include_user"], includeUserValue.boolValue == nil {
            throw MCPError.invalidParams("include_user must be a boolean")
        }
        if let chatIDRaw = args["chat_id"]?.stringValue,
           chatIDRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            throw MCPError.invalidParams("chat_id cannot be empty when provided")
        }

        let hasExplicitTabID = rawExplicitTabID(args) != nil
        let tabID: UUID
        let tabContext: TabContextSnapshot?
        if hasExplicitTabID {
            tabID = try await resolveTabIDForAgentMode(args, connectionID)
            let requestContext = try? await requireCurrentTabContext(oracleChatLogToolName)
            tabContext = (requestContext?.tabID == tabID) ? requestContext : nil
        } else {
            let currentContext = try await requireCurrentTabContext(oracleChatLogToolName)
            tabID = currentContext.tabID
            tabContext = currentContext
        }
        let targetWindow = try requireTargetWindow()
        let owner = await resolveAgentOracleOwner(tabID: tabID, targetWindow: targetWindow, tabContext: tabContext)

        let result = try await oracleVM.tool_oracleChatLog(
            args: args,
            tabID: tabID,
            agentModeSessionID: owner.agentSessionID,
            agentModeRunID: owner.runID
        )
        return .object(result)
    }

    // MARK: - ask_oracle (agent-mode only)

    func executeAskOracle(args: [String: Value]) async throws -> Value {
        try validateCommonOracleArgs(args, tool: askOracleToolName)

        guard let connectionID = ServerNetworkManager.currentConnectionID else {
            throw MCPError.invalidParams("ask_oracle requires an active MCP connection")
        }

        let message = (args["message"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let modeRaw = args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "chat"
        let exportResponse = try parseExportResponseFlag(args)
        let newChat = args["new_chat"]?.boolValue ?? false
        let chatID = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedChatID = (chatID?.isEmpty == false) ? chatID : nil
        let targetWindow = try requireTargetWindow()

        let tabID = try await resolveTabIDForAgentMode(args, connectionID)
        let requestContext = try? await requireCurrentTabContext(askOracleToolName)
        let virtualContext = (requestContext?.tabID == tabID) ? requestContext : nil
        if let normalizedChatID {
            guard let session = try await oracleVM.resolveSessionForExplicitContinuation(id: normalizedChatID, tabID: tabID) else {
                throw MCPError.invalidParams("Chat with ID '\(normalizedChatID)' not found")
            }
            guard let sessionTabID = session.composeTabID else {
                throw MCPError.invalidParams(
                    "Chat with ID '\(normalizedChatID)' is not bound to a compose tab. Use a chat_id from the current tab."
                )
            }
            guard sessionTabID == tabID else {
                throw MCPError.invalidParams(
                    "Chat with ID '\(normalizedChatID)' belongs to a different tab. ask_oracle can only continue chats from the current tab."
                )
            }
        }

        let owner = await resolveAgentOracleOwner(tabID: tabID, targetWindow: targetWindow, tabContext: virtualContext)
        let tabContext: OracleViewModel.OracleSendTabContext
        if let virtualContext, virtualContext.tabID == tabID {
            tabContext = try await oracleSendTabContext(
                from: virtualContext,
                owner: owner,
                origin: .askOracle,
                mode: modeRaw
            )
        } else {
            guard let tabSnapshot = targetWindow.workspaceManager.composeTabSnapshot(for: tabID) else {
                throw MCPError.internalError("Unable to resolve compose tab context for ask_oracle")
            }
            let lookupContext = try await oraclePackagingLookupContext(owner: owner)
            let reviewGitContext = await promptVM.freezePromptGitReviewContext(
                workspaceID: targetWindow.workspaceManager.activeWorkspace?.id,
                tabID: tabID,
                sessionID: owner.agentSessionID,
                bindings: owner.worktreeBindingState.bindings ?? [],
                base: "HEAD"
            )
            let workspaceID = targetWindow.workspaceManager.activeWorkspace?.id
            let directPackaging = OracleViewModel.OracleSendPackagingContext(
                sourceTabID: tabID,
                sourceWorkspaceID: workspaceID,
                sourceSelectionRevision: workspaceID.map {
                    targetWindow.workspaceManager.selectionRevisionForMCP(
                        workspaceID: $0,
                        tabID: tabID
                    )
                } ?? 0,
                sourceAgentSessionID: owner.agentSessionID,
                sourceAgentRunID: owner.runID,
                promptText: tabSnapshot.promptText,
                selection: tabSnapshot.selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewGitContext,
                provenance: .direct
            )
            let packaging = try await reviewPackaging(
                mode: modeRaw,
                conversationTabID: tabID,
                conversationWorkspaceID: workspaceID,
                owner: owner,
                direct: directPackaging
            )
            tabContext = OracleViewModel.OracleSendTabContext(
                tabID: tabID,
                workspaceID: workspaceID,
                origin: .askOracle,
                agentModeSessionID: owner.agentSessionID,
                agentModeRunID: owner.runID,
                packaging: packaging
            )
        }

        let destination = try oracleExportDestination(exportResponse, window: targetWindow, context: tabContext)

        var chatArgs: [String: Value] = [
            "message": .string(message),
            "mode": .string(modeRaw),
            "new_chat": .bool(newChat)
        ]
        chatArgs["additional_oracles"] = args["additional_oracles"]
        if let normalizedChatID {
            chatArgs["chat_id"] = .string(normalizedChatID)
        }

        await sendStageProgress(connectionID, askOracleToolName, "starting", "Starting Oracle...")

        let capturedChatArgs = chatArgs
        let result = try await withHeartbeat(
            connectionID,
            askOracleToolName,
            "waiting",
            "Waiting for Oracle response..."
        ) {
            try await sendChat(capturedChatArgs, promptVM, tabContext, .contextBuilderStrict)
        }

        let reply = try await deliverOracleReply(
            result, tool: askOracleToolName, mode: modeRaw, message: message, chatID: normalizedChatID,
            export: exportResponse, destination: destination
        )
        await sendStageProgress(connectionID, askOracleToolName, "complete", "Oracle complete")
        return reply
    }

    // MARK: - oracle_send

    func executeOracleSend(args: [String: Value]) async throws -> Value {
        try validateCommonOracleArgs(args, tool: oracleSendToolName)
        let message = (args["message"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let modeRaw = args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "chat"
        let exportResponse = try parseExportResponseFlag(args)

        let connectionID = ServerNetworkManager.currentConnectionID
        let runPurpose: MCPRunPurpose = if let connectionID {
            await ServerNetworkManager.shared.runPurpose(for: connectionID)
        } else {
            .unknown
        }
        let targetWindow: WindowState? = if exportResponse == true || runPurpose == .agentModeRun {
            try requireTargetWindow()
        } else if exportResponse == nil {
            try? requireTargetWindow()
        } else {
            nil
        }
        let metadata = await captureRequestMetadata()
        // The send keeps the tab chosen here. Nothing waits until it's chosen, so no other call can move the
        // connection in between.
        var context = try resolveTabContextSnapshot(metadata).snapshot
        var tabContext: OracleViewModel.OracleSendTabContext? = nil

        if runPurpose != .agentModeRun,
           let chatIDString = args["chat_id"]?.stringValue,
           !chatIDString.isEmpty
        {
            try rebindChatSessionIfNeeded(metadata, chatIDString, args["new_chat"]?.boolValue ?? false)
            context = try resolveTabContextSnapshot(metadata.followingTheConnection).snapshot
        }

        if runPurpose == .agentModeRun, let targetWindow {
            let owner = await resolveAgentOracleOwner(tabID: context.tabID, targetWindow: targetWindow, tabContext: context)
            tabContext = try await oracleSendTabContext(
                from: context,
                owner: owner,
                origin: .oracleSend,
                mode: modeRaw
            )
        } else {
            tabContext = try await oracleSendTabContext(
                from: context,
                origin: .oracleSend,
                mode: modeRaw
            )
        }

        let destination = try oracleExportDestination(exportResponse, window: targetWindow, context: tabContext)

        await sendStageProgress(connectionID, oracleSendToolName, "starting", "Starting Oracle...")

        var chatArgs = args
        chatArgs.removeValue(forKey: "export_response")

        let capturedTabContext = tabContext
        let capturedChatArgs = chatArgs
        let result = try await withHeartbeat(
            connectionID,
            oracleSendToolName,
            "waiting",
            "Waiting for Oracle response..."
        ) {
            try await sendChat(capturedChatArgs, promptVM, capturedTabContext, .contextBuilderStrict)
        }

        let reply = try await deliverOracleReply(
            result, tool: oracleSendToolName, mode: modeRaw, message: message, chatID: args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
            export: exportResponse, destination: destination
        )
        await sendStageProgress(connectionID, oracleSendToolName, "complete", "Oracle complete")
        return reply
    }

    // MARK: - Shared helpers

    private func oracleExportDestination(
        _ requested: Bool?, window: WindowState?, context: OracleViewModel.OracleSendTabContext?
    ) throws -> OracleExportDestination? {
        guard requested != false, let window else { return nil }
        do {
            return try MCPServerViewModel.makeOracleExportDestination(
                workspace: window.workspaceManager.activeWorkspace,
                windowID: window.windowID,
                tabID: context?.tabID,
                lookupContext: context?.packaging.lookupContext ?? .visibleWorkspace
            )
        } catch {
            if requested == true {
                throw error
            }
            return nil
        }
    }

    private func deliverOracleReply(
        _ result: [String: Value], tool: String, mode: String, message: String, chatID: String?,
        export: Bool?, destination: OracleExportDestination?
    ) async throws -> Value {
        let full = Value.object(result)
        guard let destination, export == true || ToolOutputFormatter.oracleGroupExceedsReplyLimit(toolName: tool, value: full)
        else { return full }
        let grouped = (result["oracle_count"]?.intValue ?? 0) > 1
        let group = grouped ? full.decode(OracleGroupResult.self) : nil
        guard !grouped || group != nil else { return full }
        do {
            let file = try await exportOracleResponse(OracleExportRequest(
                sourceTool: tool, mode: mode, message: message,
                chatID: result["chat_id"]?.stringValue ?? (chatID?.isEmpty == false ? chatID : nil),
                response: result["response"]?.stringValue, groupResult: group, destination: destination
            ))
            var reply = result
            reply["oracle_export_path"] = .string(file.path)
            reply["oracle_export_instruction"] = .string(file.instruction)
            if export == nil || ToolOutputFormatter.oracleGroupExceedsReplyLimit(toolName: tool, value: .object(reply)) {
                return ToolOutputFormatter.shortenedOracleGroup(value: full, export: file)
            }
            return .object(reply)
        } catch {
            guard grouped, !(error is CancellationError) else { throw error }
            return full
        }
    }

    private func parseExportResponseFlag(_ args: [String: Value]) throws -> Bool? {
        guard let value = args["export_response"] else { return nil }
        guard let boolValue = value.boolValue else {
            throw MCPError.invalidParams("export_response must be a boolean")
        }
        return boolValue
    }

    private func validateCommonOracleArgs(_ args: [String: Value], tool: String) throws {
        var allowedArgs = ["message", "mode", "chat_id", "new_chat"]
        if tool == oracleSendToolName {
            allowedArgs.append("model")
        }
        allowedArgs += ["export_response", "additional_oracles"]

        let unsupported = args.keys
            .filter { !$0.hasPrefix("_") && !allowedArgs.contains($0) }
            .sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams(
                "\(tool) only accepts: \(allowedArgs.joined(separator: ", ")). Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }

        for key in ["chat_id", "mode", "model"] {
            if let value = args[key], !value.isNull, value.stringValue == nil {
                throw MCPError.invalidParams("\(key) must be a string")
            }
        }
        let message = (args["message"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            throw MCPError.invalidParams("message cannot be empty")
        }

        let modeRaw = args["mode"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "chat"
        guard ["chat", "plan", "review"].contains(modeRaw) else {
            throw MCPError.invalidParams("Invalid mode: \(modeRaw). Valid modes: chat, plan, review")
        }

        if let chatIDRaw = args["chat_id"]?.stringValue,
           chatIDRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            throw MCPError.invalidParams("chat_id cannot be empty when provided")
        }
        if let newChatValue = args["new_chat"], newChatValue.boolValue == nil {
            throw MCPError.invalidParams("new_chat must be a boolean")
        }
        // Even with new_chat, oracle_send can rebind the connection to the chat's tab.
        if args["chat_id"]?.stringValue != nil, try OracleRosterContract.parseAdditionalOracles(args["additional_oracles"]) != nil {
            throw MCPError.invalidParams("Use additional_oracles only for a new conversation. Omit chat_id.")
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

    private func executeOracleModelsUtility() async throws -> Value {
        let (showModelPresets, temporarilyDisabled) = await MainActor.run {
            let store = GlobalSettingsStore.shared
            return (store.mcpShowModelPresets(), store.mcpTemporarilyDisablePresets())
        }

        let metadata = await captureRequestMetadata()
        let workspaceID = (try? resolveTabContextSnapshot(metadata))?.snapshot.workspaceID ?? oracleVM.workspaceManager.activeWorkspaceID
        let profile = oracleVM.oracleGroupProfile(workspaceID: workspaceID)
        let additional = profile.additionalOracleModelRaws ?? []
        var models: [ToolResultDTOs.ModelInfo] = []

        if showModelPresets {
            let presets = temporarilyDisabled ? [] : await ModelPresetsManager.shared.allPresets()
            if !presets.isEmpty {
                for preset in presets {
                    let supportedModes: ToolResultDTOs.SupportedModesInfo = {
                        if let modes = preset.supportedModes {
                            return ToolResultDTOs.SupportedModesInfo(
                                chat: modes.chat,
                                plan: modes.plan,
                                review: modes.review
                            )
                        }
                        return ToolResultDTOs.SupportedModesInfo(chat: true, plan: true, review: true)
                    }()
                    models.append(ToolResultDTOs.ModelInfo(
                        id: preset.id.uuidString,
                        name: preset.name,
                        description: preset.description,
                        supportedModes: supportedModes
                    ))
                }
            }
        }
        let usingPresets = !models.isEmpty
        let primary = profile.planningModelRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let missingPrimary = !usingPresets && !additional.isEmpty && primary.isEmpty
        if !usingPresets, !missingPrimary {
            try models.append(defaultCurrentChatModelInfo(groupPrimary: additional.isEmpty ? nil : primary))
        }

        func bracketedModes(_ supportedModes: ToolResultDTOs.SupportedModesInfo?) -> String {
            let modes = supportedModes ?? ToolResultDTOs.SupportedModesInfo(chat: true, plan: true, review: true)
            var items: [String] = []
            if modes.chat {
                items.append("Chat")
            }
            if modes.plan {
                items.append("Plan")
            }
            if modes.review {
                items.append("Review")
            }
            return "[\(items.joined(separator: ", "))]"
        }

        var lines = [missingPrimary ? "The Oracle primary is not configured." : "Available models:"]
        for model in models {
            let modesText = bracketedModes(model.supportedModes)
            let descText = (model.description?.isEmpty == false) ? " — \(model.description!)" : ""
            lines.append("- \(model.id): \(model.name) — modes: \(modesText)\(descText)")
        }
        if !additional.isEmpty {
            let enabled = profile.additionalOraclesEnabled
            let note = enabled ? (usingPresets ? "unavailable with Model Presets" : "ID and count") : "switched off in Settings"
            lines.append("Additional Oracles (\(note)):")
            for choice in OracleRosterContract.choices(in: additional) {
                let available = enabled && !usingPresets && !missingPrimary && configuredOracleModel(choice.id) != nil
                lines.append("- \(choice.label): \(available ? "available" : "unavailable")")
            }
        }
        return .string(lines.joined(separator: "\n"))
    }

    private func configuredOracleModel(_ raw: String) -> AIModel? {
        let resolution = PromptViewModel.mcpOraclePlanningModelResolution(
            rawValue: raw, isModelAvailable: promptVM.mcpOracleIsProviderConfigured
        )
        guard case let .configured(model) = resolution else { return nil }
        return model
    }

    private func defaultCurrentChatModelInfo(groupPrimary: String?) throws -> ToolResultDTOs.ModelInfo {
        let name: String
        if let groupPrimary {
            name = configuredOracleModel(groupPrimary)?.displayName ?? "\(groupPrimary) (unavailable)"
        } else {
            let resolution = promptVM.mcpOraclePlanningModelResolution()
            guard case let .configured(model) = resolution else {
                let message = PromptViewModel.mcpOraclePlanningModelErrorMessage(
                    for: resolution,
                    availabilityGuidance: { model in oracleModelAvailabilityGuidance(for: model) }
                ) ?? "MCP Oracle model is not configured."
                throw MCPError.invalidParams(message)
            }
            name = model.displayName
        }
        return ToolResultDTOs.ModelInfo(id: "current_chat_model", name: name, description: "MCP Oracle Model", supportedModes: nil)
    }

    private func executeLiveOracleSessions(args: [String: Value]) async throws -> Value {
        let allowedArgs: Set = ["limit", "scope", "context_id"]
        let unsupported = args.keys.filter { !$0.hasPrefix("_") && !allowedArgs.contains($0) }.sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams(
                "oracle_utils op='sessions' only accepts limit, scope, and context_id. Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }
        if let limitValue = args["limit"], limitValue.intValue == nil {
            throw MCPError.invalidParams("limit must be an integer")
        }
        if let contextIDValue = args["context_id"]?.stringValue {
            let trimmed = contextIDValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                throw MCPError.invalidParams("context_id cannot be empty when provided")
            }
            if UUID(uuidString: trimmed) == nil {
                throw MCPError.invalidParams("context_id must be a valid UUID. Use bind_context op=list to discover context_id values.")
            }
        }
        var listArgs: [String: Value] = [:]
        if let limit = args["limit"] {
            listArgs["limit"] = limit
        }
        if let scope = args["scope"] {
            listArgs["scope"] = scope
        }
        if let contextID = args["context_id"] {
            listArgs["tab_id"] = contextID
        } else if args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "tab" {
            // The call's own tab. Without one, the list falls back to the tab that the window shows.
            let metadata = await captureRequestMetadata()
            do {
                listArgs["tab_id"] = try .string(resolveTabContextSnapshot(metadata).snapshot.tabID.uuidString)
            } catch {
                if metadata.isForOneTab {
                    throw error
                }
            }
        }
        var result = try await oracleVM.tool_chatList(args: listArgs)
        result["action"] = .string("list")
        return .object(result)
    }

    private struct AgentOracleOwner {
        let agentSessionID: UUID?
        let runID: UUID?
        let worktreeBindingState: AgentSessionWorktreeBindingState
    }

    private func resolveAgentOracleOwner(
        tabID: UUID,
        targetWindow: WindowState,
        tabContext: TabContextSnapshot?
    ) async -> AgentOracleOwner {
        let agentModeViewModel = targetWindow.agentModeViewModel
        let storedSessionID = tabContext?.activeAgentSessionID
            ?? targetWindow.workspaceManager.composeTab(with: tabID)?.activeAgentSessionID
            ?? agentModeViewModel.session(for: tabID, createIfNeeded: false)?.activeAgentSessionID
        guard let storedSessionID else {
            return AgentOracleOwner(
                agentSessionID: nil,
                runID: tabContext?.runID,
                worktreeBindingState: .notApplicable
            )
        }

        let hydratedSession = await agentModeViewModel.ensureSessionReady(tabID: tabID)
        guard hydratedSession.activeAgentSessionID == storedSessionID else {
            return AgentOracleOwner(
                agentSessionID: storedSessionID,
                runID: tabContext?.runID ?? hydratedSession.runID,
                worktreeBindingState: .unavailable
            )
        }
        return AgentOracleOwner(
            agentSessionID: storedSessionID,
            runID: tabContext?.runID ?? hydratedSession.runID,
            worktreeBindingState: agentModeViewModel.worktreeBindingState(
                forAgentSessionID: storedSessionID,
                tabID: tabID
            )
        )
    }

    private func oraclePackagingLookupContext(for context: TabContextSnapshot) async throws -> WorkspaceLookupContext {
        if let authority = context.frozenFileToolAuthority {
            try await requireTargetWindow().mcpServer.validateStoredFileToolAuthority(authority, for: context)
            return authority.lookupContext
        }
        return try await requiredOracleLookupContext(source: context.fileToolLookupSource)
    }

    private func oraclePackagingLookupContext(owner: AgentOracleOwner) async throws -> WorkspaceLookupContext {
        try await requiredOracleLookupContext(
            source: AgentWorkspaceLookupContextSource(
                activeAgentSessionID: owner.agentSessionID,
                worktreeBindingState: owner.worktreeBindingState
            )
        )
    }

    private func requiredOracleLookupContext(
        source: AgentWorkspaceLookupContextSource
    ) async throws -> WorkspaceLookupContext {
        do {
            return try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                source: source,
                store: promptVM.workspaceFileContextStore
            )
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
    }

    private func oracleSendTabContext(
        from context: TabContextSnapshot,
        owner: AgentOracleOwner = AgentOracleOwner(
            agentSessionID: nil,
            runID: nil,
            worktreeBindingState: .notApplicable
        ),
        origin: OracleSendOrigin,
        mode: String
    ) async throws -> OracleViewModel.OracleSendTabContext {
        let stabilizedContext = await stabilizedVirtualContext(context)
        let lookupContext = try await oraclePackagingLookupContext(for: stabilizedContext)
        let reviewGitContext = await promptVM.freezePromptGitReviewContext(
            workspaceID: stabilizedContext.workspaceID,
            tabID: stabilizedContext.tabID,
            sessionID: owner.agentSessionID ?? stabilizedContext.activeAgentSessionID,
            bindings: owner.worktreeBindingState.bindings ?? stabilizedContext.worktreeBindings,
            base: "HEAD"
        )
        let directPackaging = OracleViewModel.OracleSendPackagingContext(
            sourceTabID: stabilizedContext.tabID,
            sourceWorkspaceID: stabilizedContext.workspaceID,
            sourceSelectionRevision: stabilizedContext.selectionRevision,
            sourceAgentSessionID: owner.agentSessionID,
            sourceAgentRunID: owner.runID,
            promptText: stabilizedContext.promptText,
            selection: stabilizedContext.selection,
            lookupContext: lookupContext,
            reviewGitContext: reviewGitContext,
            provenance: .direct
        )
        let packaging = try await reviewPackaging(
            mode: mode,
            conversationTabID: stabilizedContext.tabID,
            conversationWorkspaceID: stabilizedContext.workspaceID,
            owner: owner,
            direct: directPackaging
        )
        return OracleViewModel.OracleSendTabContext(
            tabID: stabilizedContext.tabID,
            workspaceID: stabilizedContext.workspaceID,
            origin: origin,
            agentModeSessionID: owner.agentSessionID,
            agentModeRunID: owner.runID,
            packaging: packaging
        )
    }

    private func reviewPackaging(
        mode: String,
        conversationTabID: UUID,
        conversationWorkspaceID: UUID?,
        owner: AgentOracleOwner,
        direct: OracleViewModel.OracleSendPackagingContext
    ) async throws -> OracleViewModel.OracleSendPackagingContext {
        guard mode == "review", let delegated = try await resolveDelegatedReviewPackaging(
            conversationTabID,
            conversationWorkspaceID,
            owner.agentSessionID,
            owner.runID
        ) else {
            return direct
        }
        guard owner.agentSessionID != nil, owner.runID != nil else {
            throw MCPError.invalidParams(
                "Delegated Oracle review packaging requires an exact Agent Mode session and run"
            )
        }
        guard delegated.sourceWorkspaceID == conversationWorkspaceID else {
            throw MCPError.invalidParams(
                "Delegated Oracle review packaging belongs to a different workspace"
            )
        }
        guard case .delegated = delegated.provenance else {
            throw MCPError.internalError(
                "Delegated Oracle review packaging is missing delegation provenance"
            )
        }
        return delegated
    }
}
