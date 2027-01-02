import Foundation

/// Runs `agy acp`, the ACP server of Google's Antigravity CLI, with its own prompt, tools and sign-in.
struct AntigravityACPAgentProvider: ACPAgentProvider {
    private static let notInstalled = "Install the Antigravity CLI, then sign in by running `agy` in a terminal."
    static let needsProjectFolder = "Antigravity needs an open project folder."

    /// Nil when the program isn't installed.
    private let executable: ExecutableFileIdentity?
    /// The project's folders beside the working folder, which the run request names.
    private let additionalFolders: [String]

    init(executable: ExecutableFileIdentity?, additionalFolders: [String] = []) {
        self.executable = executable
        self.additionalFolders = additionalFolders
    }

    var providerID: ACPProviderID {
        .antigravity
    }

    /// The messages hold prompts and answers, and name the account's subscription.
    var allowsRawMessageRetention: Bool {
        false
    }

    func support(for _: ACPRunRequest) async throws -> ACPSupportResult {
        executable == nil ? .unsupported(reason: Self.notInstalled) : .supported
    }

    func makeLaunchConfiguration(for request: ACPRunRequest) throws -> ACPLaunchConfiguration {
        guard let executable else {
            throw AIProviderError.invalidConfiguration(detail: Self.notInstalled)
        }
        let workingFolder = try workingFolder(of: request)
        for folder in [workingFolder] + additionalFolders {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
                throw AIProviderError.invalidConfiguration(detail: "The project folder `\(folder)` is missing on disk.")
            }
        }
        return ACPLaunchConfiguration(
            providerID: providerID,
            command: executable.canonicalPath,
            arguments: ["acp"] + additionalFolders.flatMap { ["--add-dir", $0] },
            environment: [
                // `git status` would otherwise hold the index lock that another agent's commit needs.
                "GIT_OPTIONAL_LOCKS": "0",
                // In a partial clone, reading an old file would otherwise fetch from the remote.
                "GIT_NO_LAZY_FETCH": "1"
            ],
            workingDirectory: workingFolder,
            additionalPathHints: [],
            enableDebugLogging: false,
            expectedExecutableIdentity: executable
        )
    }

    func makeSessionConfiguration(
        for request: ACPRunRequest,
        mcpServer _: RepoPromptMCPServerConfiguration
    ) throws -> ACPSessionConfiguration {
        try ACPSessionConfiguration(mode: .new, workingDirectory: workingFolder(of: request), mcpServers: [])
    }

    func buildPromptBlocks(
        for message: AgentMessage,
        request: ACPRunRequest
    ) throws -> [[String: Any]] {
        try ACPPromptContentBuilder.blocks(
            text: [message.systemPrompt, message.userMessage].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            attachments: request.attachments
        )
    }

    func normalizeSessionUpdate(
        _ payload: [String: Any],
        sessionID _: String
    ) -> [NormalizedAgentRuntimeEvent] {
        ACPDefaultSessionUpdateNormalizer.normalize(payload, providerID: providerID)
    }

    /// `agy` can log its raw messages, which hold prompts and answers.
    func stderrLineDisposition(_ line: String) -> ACPStderrLineDisposition {
        let rawMessageHeader = #"^\s*[DIWEF]\d{4}\s+(?:\d{2}:\d{2}:\d{2}(?:\.\d+)?\s+)?\d+\s+local_connection\.py(?::\d+\])?\s+RAW WS MSG\b"#
        return line.range(of: rawMessageHeader, options: .regularExpression) == nil ? .diagnosticsOnly : .discard
    }

    func normalizeError(_ error: Error) -> Error {
        if error is AIProviderError || error is CancellationError {
            return error
        }
        let description = error.localizedDescription
        if error is ExecutableFileIdentityError {
            return AIProviderError.invalidConfiguration(detail: description)
        }
        if let seconds = ACPAgentSessionController.promptSilenceSeconds(error) {
            let period = Duration.seconds(seconds).formatted(
                .units(allowed: [.minutes, .seconds], width: .wide).locale(Locale(identifier: "en_US"))
            )
            return AIProviderError.invalidResponse(
                detail: "Antigravity sent nothing for \(period), so the question was ended."
            )
        }
        // ACP reserves this code for a missing sign-in.
        if ACPAgentSessionController.jsonRPCErrorCode(error) == -32000 {
            return AIProviderError.invalidConfiguration(
                detail: "Antigravity is not signed in. Run `agy` in a terminal and sign in. \(description)"
            )
        }
        return AIProviderError.apiError(source: error)
    }

    private func workingFolder(of request: ACPRunRequest) throws -> String {
        guard let folder = request.workspacePath, !folder.isEmpty else {
            throw AIProviderError.invalidConfiguration(detail: Self.needsProjectFolder)
        }
        return folder
    }
}
