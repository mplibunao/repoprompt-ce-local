import Foundation
import JSONSchema
import MCP
import Ontology
import RepoPromptDomainRuntime

/// An unsatisfied prerequisite rejects discovery without rolling back earlier selection or binding effects.
enum MCPContextBuilderSelectionPrerequisiteError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case deferred
    case invalidated

    var description: String {
        switch self {
        case .deferred:
            "context_builder_selection_prerequisite_deferred: Context Builder discovery was not started because its selection prerequisite was deferred."
        case .invalidated:
            "context_builder_selection_prerequisite_invalidated: Context Builder discovery was not started because its selection prerequisite was invalidated."
        }
    }

    var errorDescription: String? {
        description
    }
}

/// Carries existing non-Sendable UI snapshot/DTO values through the provider's @Sendable timeline
/// wrappers without broadening their conformances. Each operation stores once and is fully awaited
/// before the owning task loads once; the lock makes that narrow handoff explicit and race-safe.
private final class ContextBuilderTimelinePhaseValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    func store(_ value: Value) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func load() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

struct ContextBuilderToolResult: Codable {
    let tabID: String
    let status: String
    let prompt: String
    let fileCount: Int
    let totalTokens: Int
    let userTotalTokens: Int?
    let tokenNote: String?
    let tokenBudget: Int?
    let promptMode: String?
    let agent: String?
    let model: String?
    let planningModel: String?
    let selection: String

    let responseType: String?
    let plan: ChatSendReply?
    let review: ChatSendReply?
    let followUpHint: String?
    var oracleExportPath: String?
    var oracleExportInstruction: String?

    enum CodingKeys: String, CodingKey {
        case tabID = "context_id"
        case status, prompt
        case fileCount = "file_count"
        case totalTokens = "total_tokens"
        case userTotalTokens = "user_total_tokens"
        case tokenNote = "token_note"
        case tokenBudget = "token_budget"
        case promptMode = "prompt_mode"
        case agent, model
        case planningModel = "planning_model"
        case selection
        case responseType = "response_type"
        case plan
        case review
        case followUpHint = "follow_up_hint"
        case oracleExportPath = "oracle_export_path"
        case oracleExportInstruction = "oracle_export_instruction"
    }

    static func continuationHint(for reply: ChatSendReply, mode: String, managed: Bool) -> String {
        let tool = managed ? "ask_oracle" : "oracle_send"
        let arguments = "{\"chat_id\":\"\(reply.shortId)\",\"message\":\"<message>\"}"
        if let count = reply.oracleGroup?.oracleCount, count > 1 {
            let scope = managed ? ", from this same agent session in this tab" : ""
            return "Continue this \(mode) conversation with all \(count) Oracles using \(tool)\(scope): \(arguments)"
        }
        let hint = "Continue this \(mode) conversation with \(tool): \(arguments)"
        guard reply.reducedToPrimaryForInactiveWorkspace else { return hint }
        return "Only the primary Oracle answered, because the target workspace isn't the one open in this window. \(hint)"
    }

    func deliveredValue(
        exportResponse: Bool?,
        requireOwnership: () async throws -> Void,
        write: (_ mode: String, _ chatID: String, _ markdown: String) async throws -> String
    ) async throws -> Value {
        let full = toMCPValue()
        let tool = MCPWindowToolName.contextBuilder
        guard let reply = plan ?? review, exportResponse != false,
              exportResponse == true || ToolOutputFormatter.oracleGroupExceedsReplyLimit(toolName: tool, value: full)
        else { return full }

        let count = reply.oracleGroup?.oracleCount
        let path: String?
        do {
            let markdown = ToolOutputFormatter.oracleReplyText(toolName: tool, value: full)
            path = try await write(responseType ?? reply.mode, reply.shortId, markdown)
        } catch {
            guard (count ?? 0) > 1, !(error is CancellationError) else { throw error }
            path = nil
        }
        // A replaced run can lose ownership without receiving a cancellation signal.
        if (count ?? 0) > 1 {
            try await requireOwnership()
            try Task.checkCancellation()
        }

        guard let path else { return full }
        let instruction = AgentOracleExport.instruction(path: path, oracleLaneCount: count)
        var exported = self
        exported.oracleExportPath = path
        exported.oracleExportInstruction = instruction
        let value = exported.toMCPValue()
        if exportResponse == nil || ToolOutputFormatter.oracleGroupExceedsReplyLimit(toolName: tool, value: value) {
            return ToolOutputFormatter.shortenedOracleGroup(value: full, export: OracleExportFile(path: path, instruction: instruction))
        }
        return value
    }

    func toMCPValue() -> Value {
        var obj: [String: Value] = [
            "context_id": .string(tabID),
            "status": .string(status),
            "prompt": .string(prompt),
            "file_count": .int(fileCount),
            "total_tokens": .int(totalTokens),
            "selection": .string(selection)
        ]

        if let userTotalTokens {
            obj["user_total_tokens"] = .int(userTotalTokens)
        }
        if let tokenNote {
            obj["token_note"] = .string(tokenNote)
        }
        if let tokenBudget {
            obj["token_budget"] = .int(tokenBudget)
        }
        if let promptMode {
            obj["prompt_mode"] = .string(promptMode)
        }
        if let agent {
            obj["agent"] = .string(agent)
        }
        if let model {
            obj["model"] = .string(model)
        }
        if let planningModel {
            obj["planning_model"] = .string(planningModel)
        }
        if let responseType {
            obj["response_type"] = .string(responseType)
        }
        if let plan {
            obj["plan"] = plan.toMCPValue()
        }
        if let review {
            obj["review"] = review.toMCPValue()
        }
        if let hint = followUpHint {
            obj["follow_up_hint"] = .string(hint)
        }
        if let oracleExportPath {
            obj["oracle_export_path"] = .string(oracleExportPath)
        }
        if let oracleExportInstruction {
            obj["oracle_export_instruction"] = .string(oracleExportInstruction)
        }

        return .object(obj)
    }
}

enum ContextBuilderResponseDisposition {
    case contextOnly
    case generate(HeadlessMode, prompt: String)
    case failed(String)
    /// Discovery completed, but its result can't support the follow-up. The reply reports the run as
    /// failed with this reason and keeps the tab, prompt and selection a failed discovery returns.
    case contextOnlyFailed(String)
}

/// Typed-prompt resolution outcome for a completed Context Builder run. `resolved` carries the prompt
/// handed to the follow-up model; each failure case names a distinct reason the provider can report
/// safely, without echoing withheld caller instructions or discovery-guideline content.
enum ContextBuilderTypedPromptResolution: Equatable {
    case resolved(String)
    /// The request carried no caller task or context and no reusable committed prompt existed.
    case missingCallerTask
    /// Caller instructions consisted only of discovery guidelines, which are withheld from the follow-up model.
    case discoveryGuidelinesOnly
    /// Caller instructions used unsupported or malformed discovery-guideline markup, so resolution failed closed.
    case malformedDiscoveryMarkup
    /// Only copied discovery output was committed and no independent caller task exists to answer.
    case onlyCopiedDiscoveryOutput
}

enum ContextBuilderTypedPromptResolver {
    private static let openingTag = "<discovery_agent-guidelines>"
    private static let closingTag = "</discovery_agent-guidelines>"
    private static let reservedName = "discovery_agent-guidelines"

    /// Outcome of stripping reserved discovery-guideline markup from caller instructions. The empty and
    /// guidelines-only cases are kept distinct so resolution can tell "caller supplied nothing" apart from
    /// "caller supplied only withheld guidelines" without re-parsing.
    private enum SanitizedCallerInstructions {
        case prompt(String)
        case empty
        case onlyGuidelines
        case malformed
    }

    static func resolve(
        effectivePrompt: String,
        usedAgentOutputAsPrompt: Bool,
        callerInstructions: String
    ) -> ContextBuilderTypedPromptResolution {
        if !usedAgentOutputAsPrompt,
           !effectivePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return .resolved(effectivePrompt)
        }
        switch sanitizeCallerInstructions(callerInstructions) {
        case let .prompt(prompt):
            return .resolved(prompt)
        case .malformed:
            return .malformedDiscoveryMarkup
        case .onlyGuidelines:
            return .discoveryGuidelinesOnly
        case .empty:
            // A committed prompt flagged as copied discovery output is deliberately not reused, so an empty
            // caller fallback means only that copied output exists; otherwise no caller task was provided at all.
            return usedAgentOutputAsPrompt ? .onlyCopiedDiscoveryOutput : .missingCallerTask
        }
    }

    private static func sanitizeCallerInstructions(_ instructions: String) -> SanitizedCallerInstructions {
        var sanitized = ""
        var cursor = instructions.startIndex
        var insideGuidelines = false
        var removedGuidelines = false

        while cursor < instructions.endIndex {
            guard instructions[cursor] == "<" else {
                if !insideGuidelines {
                    sanitized.append(instructions[cursor])
                }
                cursor = instructions.index(after: cursor)
                continue
            }

            guard let closingAngle = closingAngleIndex(in: instructions, after: cursor) else {
                let remainder = instructions[cursor...]
                guard remainder.range(of: reservedName, options: .caseInsensitive) == nil else {
                    return .malformed
                }
                if !insideGuidelines {
                    sanitized.append(contentsOf: remainder)
                }
                break
            }

            let afterTag = instructions.index(after: closingAngle)
            let tag = instructions[cursor ..< afterTag]
            if tag == openingTag {
                guard !insideGuidelines else { return .malformed }
                insideGuidelines = true
                removedGuidelines = true
            } else if tag == closingTag {
                guard insideGuidelines else { return .malformed }
                insideGuidelines = false
            } else {
                // Quote-aware tokenization keeps reserved markup inside attributes from becoming removable blocks.
                guard tag.range(of: reservedName, options: .caseInsensitive) == nil else {
                    return .malformed
                }
                if !insideGuidelines {
                    sanitized.append(contentsOf: tag)
                }
            }
            cursor = afterTag
        }

        guard !insideGuidelines else { return .malformed }
        let result = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.isEmpty {
            return .prompt(result)
        }
        return removedGuidelines ? .onlyGuidelines : .empty
    }

    private static func closingAngleIndex(
        in instructions: String,
        after openingAngle: String.Index
    ) -> String.Index? {
        var cursor = instructions.index(after: openingAngle)
        var activeQuote: Character?

        while cursor < instructions.endIndex {
            let character = instructions[cursor]
            if let quote = activeQuote {
                if character == quote {
                    activeQuote = nil
                }
            } else if character == "\"" || character == "'" {
                activeQuote = character
            } else if character == ">" {
                return cursor
            }
            cursor = instructions.index(after: cursor)
        }
        return nil
    }
}

@MainActor
final class MCPContextBuilderToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .contextBuilder

    private let runtime: MCPAppToolBinder
    private typealias Dependencies = (
        execution: MCPAppPhysicalCapabilityAdapters.Execution,
        context: MCPAppPhysicalCapabilityAdapters.Context,
        files: MCPAppPhysicalCapabilityAdapters.Files
    )

    private let dependencies: Dependencies

    init(runtime: MCPAppToolBinder, execution: MCPAppPhysicalCapabilityAdapters.Execution, context: MCPAppPhysicalCapabilityAdapters.Context, files: MCPAppPhysicalCapabilityAdapters.Files) {
        self.runtime = runtime
        dependencies = (execution: execution, context: context, files: files)
    }

    func buildTools() -> [Tool] {
        [contextBuilderTool()]
    }

    private func contextBuilderTool() -> Tool {
        runtime.tool(
            name: MCPWindowToolName.contextBuilder,
            freshnessPolicy: .providerManaged,
            description: """
            Intelligently explore the codebase and build optimal file context for a task.

            A Context Builder agent analyzes your codebase, selects relevant files within a token budget, and rewrites your instructions into a clarified prompt. Describe **what** you need, not **where** to look — the agent discovers the right files autonomously. Mention what you know and what you're unsure about; being too prescriptive narrows discovery.

            **response_type** (what happens after context building):
            | Type | Behavior |
            |------|----------|
            | (omit) or `clarify` | Context only — returns selection and prompt for you to use |
            | `question` | Answers a question about the codebase using built context |
            | `plan` | Generates implementation plan for the task |
            | `review` | Generates code review with git diff context |

            **Structuring instructions** (XML tags):
            - `<task>`: Main goal
            - `<context>`: Background, constraints, known file references
            - `<discovery_agent-guidelines>`: Optional starting hints for the agent (not passed to follow-up model). The agent explores beyond these freely — omit if you don't have specific leads.

            **Example**:
            ```
            <task>Add user authentication using JWT</task>
            <context>The app has an existing session system. See docs/auth-spec.md for requirements.</context>
            <discovery_agent-guidelines>There may be auth-related code in src/auth/ already</discovery_agent-guidelines>
            ```

            **Exporting**: Pass `export_response: true` (requires a `response_type` that generates a response) to write the result to a file and get back `oracle_export_path` plus `oracle_export_instruction`. To hand the export to a child agent, include `oracle_export_path` inside the `message` (or `messages`) you send on your next delegation call; your system prompt names the specific delegation tool available to you.

            \(MCPContextBuilderDescriptions.workflow)

            **Timing**: 30s-5min depending on codebase size and task complexity.
            """,
            annotations: .repoPromptLocalEphemeralState,
            inputSchema: .object(
                properties: [
                    "instructions": .string(description: "Your request, ideally structured with XML tags: <task> for the main goal, <context> for background/constraints/file references, <discovery_agent-guidelines> for optional starting hints. Describe what you need — the agent finds the right files."),
                    "response_type": .string(description: MCPContextBuilderDescriptions.responseType, enum: ["plan", "question", "review", "clarify"]),
                    "additional_oracles": .array(
                        description: MCPContextBuilderDescriptions.additionalOracles,
                        items: .string(), maxItems: OracleRosterContract.maximumAdditionalCount
                    ),
                    "export_response": .boolean(description: MCPContextBuilderDescriptions.exportResponse)
                ],
                required: []
            )
        ) { [dependencies] _, args in
            let connectionID = ServerNetworkManager.currentConnectionID
            return try await Self.executeContextBuilder(
                args: args,
                connectionID: connectionID,
                dependencies: dependencies
            )
        }
    }

    private static func executeContextBuilder(
        args: [String: Value],
        connectionID: UUID?,
        dependencies: Dependencies
    ) async throws -> Value {
        let instructions = args["instructions"]?.stringValue ?? ""
        let metadata = await dependencies.context.captureRequestMetadata()
        let responseType = try ContextBuilderResponseType.parse(from: args["response_type"])
        let requested = try OracleRosterContract.parseAdditionalOracles(args["additional_oracles"])
        if requested != nil, responseType?.wantsResponse != true {
            throw MCPError.invalidParams("additional_oracles requires a response_type that generates a response (plan, question, or review).")
        }
        let exportResponse: Bool?
        if let value = args["export_response"] {
            guard let boolValue = value.boolValue else {
                throw MCPError.invalidParams("export_response must be a boolean")
            }
            if boolValue, responseType?.wantsResponse != true {
                throw MCPError.invalidParams("export_response requires a response_type that generates a response (plan, question, or review).")
            }
            exportResponse = boolValue
        } else {
            exportResponse = nil
        }

        let targetWindow = try dependencies.execution.requireTargetWindow()
        let tabResolution = try await dependencies.execution.resolveContextBuilderTab(
            args,
            targetWindow,
            connectionID
        )
        let resolvedIdentity = tabResolution.identity
        let finalTabID = resolvedIdentity.tabID
        guard let workspace = targetWindow.workspaceManager.workspaces.first(where: { $0.id == resolvedIdentity.workspaceID }) else {
            throw MCPError.invalidParams("The resolved Context Builder workspace is no longer available.")
        }
        guard let workspaceContext = tabResolution.workspaceContext else {
            throw MCPError.internalError("Context Builder resolved its tab without a frozen workspace context")
        }
        let lookupContext = workspaceContext.lookupContext
        // Agent Mode reviews authorize the final selection against the frozen review target and
        // diff only the authorized checkouts. Other callers' reviews diff each selected file in
        // its own checkout, so a review can follow files selected from any repository.
        let authorizesFinalReviewSelection = tabResolution.agentModeRunID != nil
        guard let initialResultTab = targetWindow.workspaceManager.composeTab(for: resolvedIdentity) else {
            throw MCPError.internalError("Resolved Context Builder tab is unavailable in its workspace")
        }
        try await workspaceContext.validateReviewTargetAvailability(
            store: dependencies.context.promptVM.workspaceFileContextStore
        )
        let contextBuilderVM = targetWindow.contextBuilderAgentViewModel
        let selectedRoster: ContextBuilderOracleRoster?
        if let requested, let mode = responseType?.headlessMode {
            let selection = try await contextBuilderVM.selectMCPOracles(
                requested, workspaceID: resolvedIdentity.workspaceID, mode: mode, oracle: targetWindow.oracleViewModel
            )
            if !requested.isEmpty, case .single = selection {
                throw MCPError.invalidParams("A Model Preset chooses one Oracle. Omit additional_oracles or pass [].")
            }
            selectedRoster = ContextBuilderOracleRoster(selection: selection)
        } else {
            selectedRoster = nil
        }

        // Everything above only reads. The claim comes before the first step that changes caller
        // or tab state, so a call refused for a busy tab leaves both exactly as it found them.
        let tabIDForCleanup = finalTabID
        let mcpControlToken = try await MainActor.run {
            try selectedRoster?.validateWorkspace(isActive: targetWindow.workspaceManager.activeWorkspaceID == resolvedIdentity.workspaceID)
            return try contextBuilderVM.beginMCPControlledRun(
                forTabID: finalTabID,
                workspaceID: resolvedIdentity.workspaceID,
                responseType: responseType?.rawValue,
                planModelName: nil
            )
        }

        // Everything the admitted call does, run as one piece of work: until its run is registered,
        // closing the tab or the window cancels that work wherever it is suspended. Cancelling only
        // signals the step it is suspended in; the cleanup below runs once the work has unwound.
        // The auto-selection drain ends when cancelled. Provider validation is shared with other
        // callers and does not respond to this call's cancellation, and a stage-progress send has
        // no cancellation-responsive delivery, so a call cancelled in either unwinds when that
        // step returns.
        let admittedCall: @MainActor () async throws -> Value = {
            // The tab can close, or the window can start closing, during any suspension, including
            // the one between the claim and this work. Each step that changes state first confirms
            // this call still owns the tab. The check is synchronous on the main actor, so nothing
            // can run between it and a step that starts in the same turn.
            let requireControlOwnership: @MainActor @Sendable () throws -> Void = {
                try contextBuilderVM.requireMCPControlOwnership(
                    forTabID: tabIDForCleanup,
                    controlToken: mcpControlToken
                )
            }
            try requireControlOwnership()

            if tabResolution.bindCaller, let connectionID {
                let clientName = await ServerNetworkManager.shared.clientIdentifier(forConnection: connectionID)
                try requireControlOwnership()
                try dependencies.execution.bindTabForConnection(
                    connectionID,
                    clientName,
                    finalTabID,
                    resolvedIdentity.workspaceID,
                    targetWindow.windowID
                )
            }

            let targetMetadata = MCPServerViewModel.RequestMetadata(
                connectionID: connectionID ?? metadata.connectionID,
                clientName: metadata.clientName,
                windowID: targetWindow.windowID,
                runPurpose: metadata.runPurpose,
                tabContextHint: MCPServerViewModel.TabContextHint(
                    tabID: resolvedIdentity.tabID,
                    workspaceID: resolvedIdentity.workspaceID,
                    windowID: targetWindow.windowID
                ),
                explicitWindowRoutingHint: metadata.explicitWindowRoutingHint
            )
            try requireControlOwnership()
            let selectionPrerequisite = try await dependencies.files.drainReadFileAutoSelection(
                targetMetadata,
                .mirroredSelectionAndMetrics
            )
            try Task.checkCancellation()
            switch selectionPrerequisite {
            case .completed:
                break
            case .cancelled:
                throw CancellationError()
            case .deferred:
                throw MCPContextBuilderSelectionPrerequisiteError.deferred
            case .invalidated:
                throw MCPContextBuilderSelectionPrerequisiteError.invalidated
            }
            try requireControlOwnership()
            // Start the run from the tab's current prompt, not the caller's binding, which can hold an
            // older copy. The agent reads this prompt, and the run's commit can write it back to the tab.
            let nestedTabContext = try dependencies.context.refreshingPromptText(
                tabResolution.nestedTabContext,
                MCPWindowToolName.contextBuilder
            )
            let runAuthority = try await contextBuilderVM.resolveMCPRunAuthority(
                identity: resolvedIdentity,
                nestedTabContext: nestedTabContext,
                workspaceContext: workspaceContext,
                responseType: responseType?.rawValue,
                selectedRoster: selectedRoster
            )
            try requireControlOwnership()

            // swiftformat:disable conditionalAssignment
            let capturedOracleExportDestination: OracleExportDestination?
            let wantsResponse = responseType?.wantsResponse ?? false
            if exportResponse == true || (exportResponse == nil && wantsResponse && !runAuthority.configuration.oracleRoster.additional.isEmpty) {
                // Freeze the final tab's root before discovery, even for a possible automatic export.
                do {
                    capturedOracleExportDestination = try dependencies.execution.makeOracleExportDestination(
                        workspace, targetWindow.windowID, finalTabID, lookupContext
                    )
                } catch {
                    if exportResponse == true || error is CancellationError {
                        throw error
                    }
                    capturedOracleExportDestination = nil
                }
            } else {
                capturedOracleExportDestination = nil
            }
            // swiftformat:enable conditionalAssignment

            let contextBuilderTokenBudget = runAuthority.configuration.effectiveTokenBudget
            let promptManager = targetWindow.promptManager

            let planModelName: String? = await wantsResponse ? MainActor.run {
                if selectedRoster == nil,
                   GlobalSettingsStore.shared.mcpShowModelPresets(),
                   !GlobalSettingsStore.shared.mcpTemporarilyDisablePresets(),
                   let preset = ModelPresetsManager.shared.presets.first(where: {
                       responseType?.supportsPresetMode($0) == true && promptManager.isModelAvailable($0.model)
                   })
                {
                    return preset.model.displayName
                }

                return runAuthority.configuration.oracleRoster.primary
                    .flatMap(AIModel.fromModelName)?.displayName
            } : nil

            let sendStageProgress = dependencies.execution.sendStageProgress
            let progressTimeline = ContextBuilderMCPProgressTimeline { event in
                await sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    event.stage,
                    event.message
                )
            }
            let progressReporter: ContextBuilderMCPProgressReporter = { phase in
                await progressTimeline.transition(to: phase)
            }
            let activityReporter: ContextBuilderMCPActivityReporter = { phase, message in
                await progressTimeline.reportActivity(phase: phase, message: message)
            }

            func runContextBuilderAndPlan() async throws -> Value {
                await dependencies.execution.sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    "starting",
                    "Starting context builder..."
                )

                await dependencies.execution.sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    "discovering",
                    "Running Context Builder agent..."
                )
                let snapshot = try await withTimelinePhaseCompletion(progressTimeline) {
                    try await withHeartbeat(
                        connectionID: connectionID,
                        tool: MCPWindowToolName.contextBuilder,
                        stage: "discovering",
                        message: "Still building context...",
                        timeline: progressTimeline
                    ) {
                        try await contextBuilderVM.runContextBuilderForMCP(
                            authority: runAuthority,
                            instructionsOverride: instructions.isEmpty ? nil : instructions,
                            planModelName: planModelName,
                            workspaceContext: workspaceContext,
                            mcpControlToken: mcpControlToken,
                            progressReporter: progressReporter,
                            activityReporter: activityReporter
                        )
                    }
                }

                await dependencies.execution.sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    "discovered",
                    "Context Builder run complete, building selection..."
                )

                await progressTimeline.transition(to: .selectionReplyRendering)
                let renderedSelection = ContextBuilderTimelinePhaseValue<(
                    resultTab: ComposeTabState,
                    effectivePrompt: String,
                    status: String,
                    selection: StoredSelection,
                    fileCount: Int,
                    reply: ToolResultDTOs.SelectionReply,
                    formatted: String
                )>()
                try await withTimelinePhaseCompletion(progressTimeline) {
                    try await withHeartbeat(
                        connectionID: connectionID,
                        tool: MCPWindowToolName.contextBuilder,
                        stage: "processing",
                        message: "Still rendering Context Builder selection...",
                        timeline: progressTimeline
                    ) {
                        let committedResultTab: ComposeTabState?
                        if let committedTab = snapshot.committedTab {
                            guard committedTab.nestedRunID == snapshot.runID,
                                  committedTab.identity == resolvedIdentity,
                                  committedTab.tab.id == finalTabID
                            else {
                                throw MCPError.internalError(
                                    "Context Builder committed tab identity does not match the completed run"
                                )
                            }
                            if snapshot.terminalDisposition == .completed {
                                let canonicalState = await MainActor.run { () -> (ComposeTabState?, UInt64) in
                                    let manager = targetWindow.workspaceManager
                                    return (
                                        manager.composeTab(for: committedTab.identity),
                                        manager.selectionRevisionForMCP(
                                            workspaceID: committedTab.identity.workspaceID,
                                            tabID: committedTab.identity.tabID
                                        )
                                    )
                                }
                                let committedSnapshotIsCurrent: Bool = if responseType == .review {
                                    canonicalState.1 == committedTab.selectionRevision
                                        && canonicalState.0?.selection == committedTab.tab.selection
                                } else {
                                    canonicalState.1 >= committedTab.selectionRevision
                                        && (
                                            canonicalState.1 != committedTab.selectionRevision
                                                || canonicalState.0?.selection == committedTab.tab.selection
                                        )
                                }
                                guard committedSnapshotIsCurrent else {
                                    throw MCPError.internalError(
                                        "Context Builder committed tab snapshot is no longer valid"
                                    )
                                }
                            }
                            committedResultTab = committedTab.tab
                        } else {
                            committedResultTab = nil
                        }

                        let resultTab: ComposeTabState
                        switch snapshot.terminalDisposition {
                        case .completed:
                            guard let committedResultTab else {
                                throw MCPError.internalError(
                                    "Context Builder completed without an exact committed tab snapshot"
                                )
                            }
                            resultTab = committedResultTab
                        case .cancelled, .failed:
                            // Cancellation or failure after a successful commit must report the exact
                            // committed prompt and selection. Pre-commit outcomes retain the immutable
                            // initial tab instead of consulting mutable active-tab state.
                            resultTab = committedResultTab ?? initialResultTab
                        }

                        let overrides = resultTab.contextOverrides
                        let effectivePrompt = overrides.useOverridePrompt
                            ? overrides.overridePromptText
                            : resultTab.promptText
                        let status = switch snapshot.terminalDisposition {
                        case .completed: "completed"
                        case .cancelled: "cancelled"
                        case let .failed(message): "failed: \(message)"
                        }

                        try workspaceContext.validateAvailability()
                        let selection = resultTab.selection
                        let reply = try await dependencies.execution.buildTabSelectionReply(
                            selection,
                            false,
                            .relative,
                            .auto,
                            lookupContext,
                            tabResolution.reviewGitContext
                        )
                        renderedSelection.store((
                            resultTab: resultTab,
                            effectivePrompt: effectivePrompt,
                            status: status,
                            selection: selection,
                            fileCount: selection.selectedPaths.count,
                            reply: reply,
                            formatted: ToolOutputFormatter.formatSelectionReplyToString(reply)
                        ))
                    }
                }
                guard let renderedSelection = renderedSelection.load() else {
                    throw MCPError.internalError(
                        "Context Builder selection reply rendering completed without a result"
                    )
                }
                let resultTab = renderedSelection.resultTab
                let effectivePrompt = renderedSelection.effectivePrompt
                var status = renderedSelection.status
                let sel = renderedSelection.selection
                let fileCount = renderedSelection.fileCount
                let selectionReply = renderedSelection.reply
                let formattedSelection = renderedSelection.formatted

                var planReply: ChatSendReply? = nil
                var reviewReply: ChatSendReply? = nil
                var followUpHint: String? = nil

                let responseDisposition = Self.responseDisposition(
                    responseType: responseType,
                    terminalDisposition: snapshot.terminalDisposition,
                    selection: sel,
                    usedAgentOutputAsPrompt: snapshot.usedAgentOutputAsPrompt,
                    effectivePrompt: effectivePrompt,
                    callerInstructions: instructions
                )
                var resultPrompt = effectivePrompt
                if let message = Self.replyFailure(
                    terminalDisposition: snapshot.terminalDisposition,
                    responseDisposition: responseDisposition
                ) {
                    await contextBuilderVM.noteReplyFailure(
                        forTabID: tabIDForCleanup, controlToken: mcpControlToken, message: message
                    )
                }

                switch responseDisposition {
                case .contextOnly:
                    break
                case let .contextOnlyFailed(reason):
                    status = "failed: \(reason)"
                case let .failed(message):
                    throw MCPError.internalError(message)
                case let .generate(mode, prompt):
                    resultPrompt = prompt
                    try Task.checkCancellation()
                    let finalReviewAuthorization: ContextBuilderFinalReviewAuthorization?
                    if mode == .review, authorizesFinalReviewSelection {
                        guard case .completed = snapshot.terminalDisposition,
                              let committedTab = snapshot.committedTab
                        else {
                            throw MCPError.internalError(
                                "Context Builder review requires an exact completed selection snapshot"
                            )
                        }

                        await progressTimeline.transition(to: .reviewSelectionAuthorization)
                        let retainedAuthorization =
                            ContextBuilderTimelinePhaseValue<ContextBuilderFinalReviewAuthorization>()
                        try await withTimelinePhaseCompletion(progressTimeline) {
                            try await withHeartbeat(
                                connectionID: connectionID,
                                tool: MCPWindowToolName.contextBuilder,
                                stage: "generating",
                                message: "Still authorizing Context Builder review selection...",
                                timeline: progressTimeline
                            ) {
                                await dependencies.execution.beforeContextBuilderFinalReviewAuthorization()
                                let preAuthorizationCanonical = await MainActor.run {
                                    () -> (ComposeTabState?, UInt64) in
                                    let manager = targetWindow.workspaceManager
                                    return (
                                        manager.composeTab(for: committedTab.identity),
                                        manager.selectionRevisionForMCP(
                                            workspaceID: committedTab.identity.workspaceID,
                                            tabID: committedTab.identity.tabID
                                        )
                                    )
                                }
                                guard preAuthorizationCanonical.1 == committedTab.selectionRevision,
                                      preAuthorizationCanonical.0?.selection == sel
                                else {
                                    throw MCPError.invalidParams(
                                        "Context Builder review selection changed before final repository authorization."
                                    )
                                }

                                let authorization = try await workspaceContext.authorizeFinalReviewSelection(
                                    sel,
                                    workspaceID: committedTab.identity.workspaceID,
                                    tabID: committedTab.identity.tabID,
                                    selectionRevision: committedTab.selectionRevision,
                                    store: dependencies.context.promptVM.workspaceFileContextStore
                                )
                                await dependencies.execution.didFinalizeContextBuilderReview(authorization)

                                let finalCanonical = await MainActor.run {
                                    () -> (ComposeTabState?, UInt64) in
                                    let manager = targetWindow.workspaceManager
                                    return (
                                        manager.composeTab(for: committedTab.identity),
                                        manager.selectionRevisionForMCP(
                                            workspaceID: committedTab.identity.workspaceID,
                                            tabID: committedTab.identity.tabID
                                        )
                                    )
                                }
                                guard finalCanonical.1 == committedTab.selectionRevision,
                                      finalCanonical.0?.selection == sel
                                else {
                                    throw MCPError.invalidParams(
                                        "Context Builder review selection changed after final repository authorization."
                                    )
                                }
                                retainedAuthorization.store(authorization)
                            }
                        }
                        guard let authorization = retainedAuthorization.load() else {
                            throw MCPError.internalError(
                                "Context Builder review authorization completed without retained authority"
                            )
                        }
                        finalReviewAuthorization = authorization
                    } else {
                        finalReviewAuthorization = nil
                    }

                    if mode == .review, authorizesFinalReviewSelection, finalReviewAuthorization == nil {
                        throw MCPError.internalError(
                            "Context Builder review final authorization was not retained"
                        )
                    }

                    let modeLabel = responseType?.generationLabel ?? "question"
                    await dependencies.execution.sendStageProgress(
                        connectionID,
                        MCPWindowToolName.contextBuilder,
                        "generating",
                        "Generating \(modeLabel)..."
                    )

                    let reply = try await withTimelinePhaseCompletion(progressTimeline) {
                        try await withHeartbeat(
                            connectionID: connectionID,
                            tool: MCPWindowToolName.contextBuilder,
                            stage: "generating",
                            message: "Still generating \(modeLabel)...",
                            timeline: progressTimeline
                        ) { @MainActor in
                            // The heartbeat suspends before it runs this, so the check belongs
                            // here, in the turn that starts generation.
                            try requireControlOwnership()
                            return try await dependencies.execution.runMCPPlanOrQuestion(
                                contextBuilderVM,
                                resolvedIdentity,
                                tabResolution.agentModeSessionID,
                                tabResolution.agentModeRunID,
                                mode,
                                prompt,
                                sel,
                                lookupContext,
                                tabResolution.reviewGitContext,
                                finalReviewAuthorization,
                                progressReporter,
                                activityReporter
                            )
                        }
                    }

                    if mode == .review {
                        reviewReply = reply
                    } else {
                        planReply = reply
                    }
                    followUpHint = ContextBuilderToolResult.continuationHint(
                        for: reply, mode: modeLabel, managed: tabResolution.agentModeRunID != nil
                    )
                }

                await dependencies.execution.sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    "complete",
                    "Context builder complete"
                )

                let normalizedTokens = selectionReply.totalTokens ?? 0
                let userTokens = selectionReply.userCopyTokens
                let userTotalTokens: Int?
                let tokenNote: String?
                if let ut = userTokens, ut != normalizedTokens {
                    userTotalTokens = ut
                    let codemapDelta = normalizedTokens - ut
                    tokenNote = "Difference: \(codemapDelta) codemap tokens (API signatures). Your preset excludes these, so exports use \(ut) file tokens, not \(normalizedTokens)."
                } else {
                    userTotalTokens = nil
                    tokenNote = nil
                }

                let result = ContextBuilderToolResult(
                    tabID: resultTab.id.uuidString,
                    status: status,
                    prompt: resultPrompt,
                    fileCount: fileCount,
                    totalTokens: normalizedTokens,
                    userTotalTokens: userTotalTokens,
                    tokenNote: tokenNote,
                    tokenBudget: contextBuilderTokenBudget,
                    promptMode: "rewrite",
                    agent: snapshot.agentKind?.rawValue ?? runAuthority.agentKind.rawValue,
                    model: snapshot.modelRaw ?? runAuthority.modelRaw,
                    planningModel: planModelName,
                    selection: formattedSelection,
                    responseType: responseType?.rawValue,
                    plan: planReply,
                    review: reviewReply,
                    followUpHint: followUpHint
                )
                guard let capturedOracleExportDestination else { return result.toMCPValue() }
                return try await result.deliveredValue(exportResponse: exportResponse, requireOwnership: requireControlOwnership) { exportMode, chatID, markdown in
                    try await requireControlOwnership()
                    let exportPath = try await dependencies.execution.resolveDefaultOracleExportPath(
                        exportMode,
                        chatID,
                        capturedOracleExportDestination
                    )
                    try await requireControlOwnership()
                    return try await dependencies.execution.writeGeneratedOracleExportFile(
                        exportPath,
                        markdown,
                        capturedOracleExportDestination
                    )
                }
            }
            return try await runContextBuilderAndPlan()
        }

        return try await AsyncScope.withCleanup({}, cleanup: {
            await contextBuilderVM.clearMCPControlledRun(
                forTabID: tabIDForCleanup,
                controlToken: mcpControlToken
            )
        }) {
            try await contextBuilderVM.performAdmittedMCPCall(
                forTabID: tabIDForCleanup,
                controlToken: mcpControlToken,
                admittedCall
            )
        }
    }

    /// The two failures of a call that end in a reply instead of an error: a failed discovery, and an empty selection
    /// where a plan or an answer was asked for.
    nonisolated static func replyFailure(
        terminalDisposition: ContextBuilderRunTerminalOutcome,
        responseDisposition: ContextBuilderResponseDisposition
    ) -> String? {
        if case let .failed(message) = terminalDisposition {
            return message
        }
        if case let .contextOnlyFailed(reason) = responseDisposition {
            return reason
        }
        return nil
    }

    nonisolated static func responseDisposition(
        responseType: ContextBuilderResponseType?,
        terminalDisposition: ContextBuilderRunTerminalOutcome,
        selection: StoredSelection,
        usedAgentOutputAsPrompt: Bool,
        effectivePrompt: String,
        callerInstructions: String
    ) -> ContextBuilderResponseDisposition {
        guard responseType?.wantsResponse == true else { return .contextOnly }

        switch terminalDisposition {
        case .cancelled, .failed:
            return .contextOnly
        case .completed:
            let prompt: String
            switch ContextBuilderTypedPromptResolver.resolve(
                effectivePrompt: effectivePrompt,
                usedAgentOutputAsPrompt: usedAgentOutputAsPrompt,
                callerInstructions: callerInstructions
            ) {
            case let .resolved(resolvedPrompt):
                prompt = resolvedPrompt
            case .missingCallerTask:
                return .failed(typedPromptFailure(
                    responseType,
                    reason: "the request included no caller task or context to answer"
                ))
            case .onlyCopiedDiscoveryOutput:
                return .failed(typedPromptFailure(
                    responseType,
                    reason: "only copied discovery output is available and no independent caller task was provided"
                ))
            case .discoveryGuidelinesOnly:
                return .failed(typedPromptFailure(
                    responseType,
                    reason: "the caller instructions contained only discovery guidelines, which are withheld from the follow-up model"
                ))
            case .malformedDiscoveryMarkup:
                return .failed(typedPromptFailure(
                    responseType,
                    reason: "the caller instructions used unsupported or malformed discovery-guideline markup"
                ))
            }
            // A plan or answer generated from an empty selection reads like one generated from the code,
            // so the caller can't tell it apart. Review refuses an empty selection when it resolves its targets.
            if selection.isEmptyForSelectedFileTree,
               let responseType,
               responseType == .plan || responseType == .question
            {
                return .contextOnlyFailed(
                    "context_builder_discovery_empty: Context Builder discovery finished with no files selected, "
                        + "so the \(responseType.rawValue) request was not sent."
                )
            }
            guard let mode = responseType?.headlessMode else {
                return .failed("Context Builder requested response mode is unavailable")
            }
            return .generate(mode, prompt: prompt)
        }
    }

    /// Composes a safe typed-prompt failure message. `reason` names why resolution failed without echoing
    /// withheld caller instructions or discovery-guideline content; "without a prompt" stays the stable stem.
    private nonisolated static func typedPromptFailure(
        _ responseType: ContextBuilderResponseType?,
        reason: String
    ) -> String {
        "Context Builder completed without a prompt for the requested \(responseType?.rawValue ?? "response"): \(reason)"
    }

    private static func withHeartbeat<T: Sendable>(
        connectionID: UUID?,
        tool: String,
        stage: String,
        message: String,
        timeline: ContextBuilderMCPProgressTimeline? = nil,
        interval: Duration = .seconds(30),
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let connectionID else {
            return try await operation()
        }
        let shouldSendProgress = await ServerNetworkManager.shared.supportsProgressNotifications(connectionID: connectionID)
        guard shouldSendProgress else {
            return try await operation()
        }

        let heartbeatTask = Task {
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: interval)
                    try Task.checkCancellation()
                    let heartbeat: (stage: String, message: String) = if let timeline {
                        await timeline.heartbeat(
                            fallbackStage: stage,
                            fallbackMessage: message
                        )
                    } else {
                        (stage, message)
                    }
                    await ServerNetworkManager.shared.sendProgress(
                        for: connectionID,
                        tool: tool,
                        kind: .heartbeat,
                        stage: heartbeat.stage,
                        message: heartbeat.message
                    )
                }
            } catch {
                // Cancellation is the expected completion path.
            }
        }
        defer { heartbeatTask.cancel() }
        return try await operation()
    }

    private static func withTimelinePhaseCompletion<T: Sendable>(
        _ timeline: ContextBuilderMCPProgressTimeline,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        do {
            let result = try await operation()
            await timeline.finishCurrentPhase()
            await timeline.flush()
            return result
        } catch {
            await timeline.finishCurrentPhase()
            await timeline.flush()
            throw error
        }
    }
}
