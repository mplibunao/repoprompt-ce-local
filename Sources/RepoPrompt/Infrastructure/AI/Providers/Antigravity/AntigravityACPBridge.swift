import Foundation

/// Builds the bridge that puts one question to a model through `agy acp`.
enum AntigravityACPBridge {
    /// In this mode `agy` asks before it edits or runs a command, and the app approves each request once.
    private static let sessionMode = "default"
    /// `agy` sends nothing while a command runs, so a long build or test is silent for as long as it takes.
    private static let silenceLimit: TimeInterval = 100 * 60

    static func make(
        model: String,
        workingFolder: String,
        additionalFolders: [String] = [],
        launchResolver: AntigravityLaunchResolver = AntigravityLaunchResolver(),
        silenceLimit: TimeInterval = Self.silenceLimit,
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
                    diagnosticSink: diagnosticSink,
                    requestTimeouts: .init(bootstrapSeconds: 30, promptSilenceSeconds: silenceLimit)
                )
            },
            beforePrompt: { controller, request in
                try await setModeAndModel(request, on: controller)
            },
            requiresSetModel: true,
            requiredModeID: sessionMode,
            approvalPolicy: .declineUnsupported
        )
    }

    private static func setModeAndModel(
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
    }
}
