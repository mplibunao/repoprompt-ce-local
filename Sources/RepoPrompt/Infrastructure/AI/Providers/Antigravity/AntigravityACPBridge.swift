import Foundation

/// Builds the bridge that puts one question to a model through `agy acp`.
enum AntigravityACPBridge {
    /// In this mode `agy` asks before it edits or runs a command, and the app approves each request once.
    private static let sessionMode = "default"

    static func make(
        model: String,
        workingFolder: String,
        additionalFolders: [String] = [],
        launchResolver: AntigravityLaunchResolver = AntigravityLaunchResolver(),
        diagnosticSink: ACPAgentSessionController.DiagnosticSink? = nil
    ) -> ACPHeadlessAgentProviderBridge {
        ACPHeadlessAgentProviderBridge(
            providerName: ACPProviderID.antigravity.displayName,
            makeProvider: {
                try await AntigravityACPAgentProvider(
                    executable: launchResolver.resolve(),
                    additionalFolders: additionalFolders
                )
            },
            makeRequest: { _, _ in
                ACPRunRequest(
                    agentKind: nil,
                    modelString: model,
                    workspacePath: workingFolder,
                    resumeSessionID: nil,
                    attachments: [],
                    taskLabelKind: nil,
                    sessionModeID: sessionMode,
                    autoApproveAllToolPermissions: true
                )
            },
            makeController: { provider, request, _ in
                try ACPAgentSessionController(
                    provider: provider,
                    runRequest: request,
                    diagnosticSink: diagnosticSink
                )
            },
            beforePrompt: { controller, request in
                try await confirmModeAndModel(request, on: controller)
            },
            requiresSetModel: true,
            approvalPolicy: .declineUnsupported
        )
    }

    private static func confirmModeAndModel(
        _ request: ACPRunRequest,
        on controller: ACPAgentSessionController
    ) async throws {
        let model = request.modelString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // The controller leaves the model alone for these, and `agy` would answer with any model.
        guard !model.isEmpty, model.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame else {
            throw AIProviderError.invalidConfiguration(detail: "Choose an Antigravity model.")
        }
        try await controller.setSessionMode(sessionMode)
        // `agy` can report a model as current that it hasn't loaded, and then fails the prompt.
        try await controller.setSessionModel(model, forceRPC: true)
        // Checked last, because the answer to the model change can name another mode, and because setting
        // "default" does nothing for an agent that reports no modes.
        guard await controller.currentSessionModeID() == sessionMode else {
            throw AIProviderError.invalidConfiguration(
                detail: "Antigravity did not confirm its default permission mode, so nothing was sent."
            )
        }
    }
}
