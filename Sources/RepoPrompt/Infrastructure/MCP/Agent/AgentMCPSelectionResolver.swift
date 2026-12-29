import Foundation
import MCP

// SEARCH-HELPER: model_id, compound identifier, task label, agent+model resolution, MCP parsing, global role defaults
// Related:
// - AgentModelSelectionID.swift (compound ID format)
// - AgentModelCatalog.swift (discovery/validation/task label recommendations)
// - MCPAgentRoleDefaultsService.swift (scoped role-default overrides)
// - AgentRunMCPToolService.swift / AgentManageMCPToolService.swift (consumers)

/// Resolves `model_id` into agent + model for session configuration.
///
/// Accepts two forms:
/// 1. **Task label**: `explore`, `engineer`, `pair`, `design` — auto-picks the effective role default
/// 2. **Compound ID**: `claudeCode:sonnet`, `codexExec:gpt-5.4-high` — explicit selection
enum AgentMCPSelectionResolver {
    #if DEBUG
        /// DEBUG-only isolation for role-pin capture and delivery tests. When set, role-defaults
        /// resolution reads this store instead of the shared on-disk `GlobalSettingsStore`, so
        /// tests can stage role pins without writing Agent Models profiles to the user's real
        /// settings file. Unset — which is every production build — resolves exactly as before.
        @MainActor
        static var testRoleDefaultsStore: (any MCPAgentRoleDefaultsStoring)?
    #endif

    /// The role-defaults store role resolution reads. Production always returns `nil`, so
    /// `resolveRoleSelection` reads `GlobalSettingsStore.shared`.
    @MainActor
    private static func roleDefaultsStoreForResolution() -> (any MCPAgentRoleDefaultsStoring)? {
        #if DEBUG
            testRoleDefaultsStore
        #else
            nil
        #endif
    }

    typealias RoleSelectionProvider = @MainActor (
        _ role: AgentModelCatalog.TaskLabelKind,
        _ availability: AgentModelCatalog.AvailabilityContext
    ) -> AgentModelCatalog.NormalizedAgentSelection?

    struct ResolvedSelection {
        let agentRaw: String?
        let modelRaw: String?
        /// The resolved task label kind, if the selection was role-driven.
        /// `nil` when the model_id was a compound ID or no role was involved.
        let taskLabelKind: AgentModelCatalog.TaskLabelKind?
        /// The role's stored model-parameter pin (e.g. an OpenCode effort level) captured *with*
        /// the role resolution, so a caller inherits a baseline without re-reading the profile
        /// after awaited setup. Empty for compound IDs and non-role selections.
        ///
        /// ⚠️ Every launch path that consumes a `ResolvedSelection` must also deliver this to the
        /// session before the run starts — via `mcpStageModelParameterSelections` (`agent_run`
        /// start, `agent_explore` start) or `mcpConfigureSession`/`mcpApplyModelParameterSelections`
        /// (`agent_manage` create/resume). Resolving it and forwarding only agent/model silently
        /// drops the user's choice and runs at the provider default; `agent_explore` shipped that
        /// bug. Capture it with the resolution — never re-read role settings after awaited setup.
        let modelParameterSelections: [ACPModelParameterSelection]
    }

    /// Resolves a `model_id` string into agent + model components.
    ///
    /// - If `modelID` is nil/empty and `defaultTaskLabel` is provided, resolves that role's effective default.
    /// - If `modelID` is nil/empty and no default is provided, returns nils (use agent defaults).
    /// - Task labels (`explore`, `engineer`, `pair`, `design`) resolve through effective role defaults.
    /// - Compound IDs are validated against the catalog and are never rewritten by role defaults.
    ///
    /// - Throws: `MCPError.invalidParams` for unrecognized or invalid IDs.
    @MainActor
    static func resolve(
        modelID: String?,
        defaultTaskLabel: AgentModelCatalog.TaskLabelKind? = nil,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        workspaceID: UUID? = nil,
        roleSelectionProvider: RoleSelectionProvider? = nil
    ) throws -> ResolvedSelection {
        let trimmed = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else {
            // No explicit model_id — use default global role if provided
            if let defaultKind = defaultTaskLabel,
               let resolved = resolveRoleSelection(defaultKind, availability: availability, workspaceID: workspaceID, roleSelectionProvider: roleSelectionProvider)
            {
                return ResolvedSelection(
                    agentRaw: resolved.selection.agent.rawValue,
                    modelRaw: resolved.selection.modelRaw,
                    taskLabelKind: defaultKind,
                    modelParameterSelections: resolved.modelParameters
                )
            }
            return ResolvedSelection(agentRaw: nil, modelRaw: nil, taskLabelKind: nil, modelParameterSelections: [])
        }

        // Try task label first (no colon = not a compound ID)
        if !trimmed.contains(":") {
            let lowered = trimmed.lowercased()
            if let entry = AgentModelCatalog.taskLabels.first(where: { $0.label == lowered }) {
                guard let resolved = resolveRoleSelection(entry.kind, availability: availability, workspaceID: workspaceID, roleSelectionProvider: roleSelectionProvider) else {
                    throw MCPError.invalidParams("No available agent/model for task label '\(trimmed)'.")
                }
                return ResolvedSelection(
                    agentRaw: resolved.selection.agent.rawValue,
                    modelRaw: resolved.selection.modelRaw,
                    taskLabelKind: entry.kind,
                    modelParameterSelections: resolved.modelParameters
                )
            }
            let knownLabels = AgentModelCatalog.taskLabels.map(\.label).joined(separator: ", ")
            throw MCPError.invalidParams(
                "Unknown model_id '\(trimmed)'. Use a task label (\(knownLabels)) or a compound ID from agent_manage op=list_agents."
            )
        }

        // Parse compound ID
        guard let parsed = AgentModelSelectionID.parse(trimmed) else {
            throw MCPError.invalidParams(
                "Invalid model_id '\(trimmed)'. Use agent_manage op=list_agents to get valid model_id values."
            )
        }

        guard let agent = AgentProviderKind(rawValue: parsed.agentRaw) else {
            throw MCPError.invalidParams(
                "Unknown agent '\(parsed.agentRaw)' in model_id. Use agent_manage op=list_agents."
            )
        }

        guard AgentModelCatalog.isAgentAvailable(agent, availability: availability) else {
            throw MCPError.invalidParams(
                "Agent '\(parsed.agentRaw)' is currently unavailable."
            )
        }

        // Codex is intentionally permissive for dynamic/stale model IDs
        if agent != .codexExec {
            guard AgentModelCatalog.isValid(rawModel: parsed.modelRaw, for: agent, availability: availability),
                  !ClaudeCompatibleModelCatalogAdapter.isUnsupportedNativeSelection(parsed.modelRaw, for: agent)
            else {
                if agent == .claudeCode, let message = unsupportedEffortMessage(parsed.modelRaw, availability: availability) {
                    throw MCPError.invalidParams(message)
                }
                throw MCPError.invalidParams(
                    "Model '\(parsed.modelRaw)' is not valid for agent '\(parsed.agentRaw)'. Use agent_manage op=list_agents."
                )
            }
        }

        return ResolvedSelection(
            agentRaw: parsed.agentRaw,
            modelRaw: parsed.modelRaw,
            taskLabelKind: nil,
            modelParameterSelections: []
        )
    }

    private static func unsupportedEffortMessage(_ raw: String, availability: AgentModelCatalog.AvailabilityContext) -> String? {
        let selection = ClaudeModelSpecifier(raw: raw)
        guard let base = selection.baseModel, !base.contains(":"), let effort = selection.effortLevel,
              AgentModelCatalog.isValid(rawModel: base, for: .claudeCode, availability: availability)
        else { return nil }
        let offered = AgentModelCatalog.supportedClaudeEfforts(forSelectedModelRaw: base, agentKind: .claudeCode)
        guard !offered.contains(effort) else { return nil }
        let correction = offered.isEmpty
            ? "Use 'claudeCode:\(base)' without an effort."
            : "Choose one of \(offered.map(\.rawValue).joined(separator: ", "))."
        return "Model '\(base)' doesn't offer effort '\(effort.rawValue)'. \(correction)"
    }

    @MainActor
    private static func resolveRoleSelection(
        _ role: AgentModelCatalog.TaskLabelKind,
        availability: AgentModelCatalog.AvailabilityContext,
        workspaceID: UUID?,
        roleSelectionProvider: RoleSelectionProvider?
    ) -> (selection: AgentModelCatalog.NormalizedAgentSelection, modelParameters: [ACPModelParameterSelection])? {
        if let provided = roleSelectionProvider?(role, availability) {
            return (provided, [])
        }
        // One store for the whole resolution, so the pin fallback reads what `effectiveSelection` read.
        let store = roleDefaultsStoreForResolution() ?? GlobalSettingsStore.shared
        if let resolution = MCPAgentRoleDefaultsService.effectiveSelection(
            for: role,
            availability: availability,
            workspaceID: workspaceID,
            settingsStore: store
        ) {
            return (resolution.effective, resolution.modelParameters)
        }
        // No recommendation for this role: an executable stored pin still applies.
        if let stored = MCPAgentRoleDefaultsService.executableStoredSelection(
            for: role,
            overrides: store.mcpAgentRoleOverrides(workspaceID: workspaceID),
            roleModelParameters: store.mcpAgentRoleModelParameters(workspaceID: workspaceID),
            availability: availability
        ) {
            return (stored.selection, stored.modelParameters)
        }
        guard let fallback = AgentModelCatalog.resolveTaskLabelKind(role, availability: availability) else {
            return nil
        }
        return (fallback, [])
    }
}
