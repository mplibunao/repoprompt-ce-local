import Foundation

/// Reads the models that the user's `agy` offers, for the settings' Connect and Refresh models.
enum AntigravityModelDiscovery {
    /// The `UserDefaults` flag that Connect sets and Disconnect clears. The saved models stay after a Disconnect.
    static let connectedKey = "AntigravityCLIConnected"

    /// The app's running discoveries. Its quit shuts this down, which ends their processes and removes their folders.
    static let checks = ACPTaskRunner()

    /// Starts `agy acp` in an empty folder of its own, opens a session and ends the process. It sends no prompt and
    /// no authentication call. The controller saves the models that the session lists.
    static func discover(
        launchResolver: AntigravityLaunchResolver = AntigravityLaunchResolver(),
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        checks: ACPTaskRunner = Self.checks
    ) async throws {
        try await checks.run {
            try await readModels(launchResolver: launchResolver, temporaryDirectory: temporaryDirectory)
        }
    }

    private static func readModels(
        launchResolver: AntigravityLaunchResolver,
        temporaryDirectory: URL
    ) async throws {
        let folder = temporaryDirectory.appendingPathComponent("rp-agy-connect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: folder) }

        let provider = try await AntigravityACPAgentProvider(executable: launchResolver.resolve())
        let request = ACPRunRequest(
            agentKind: nil,
            modelString: nil,
            workspacePath: folder.path,
            resumeSessionID: nil,
            attachments: [],
            taskLabelKind: nil
        )
        let support = try await provider.support(for: request)
        if case let .unsupported(reason) = support {
            throw AIProviderError.invalidConfiguration(detail: reason)
        }
        let models: ACPDiscoveredSessionModels?
        do {
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request)
            // This session's own list: the saved one can be from an earlier session.
            models = try await controller.runThenShutDown { controller in
                _ = try await controller.bootstrap()
                return await controller.currentDiscoveredSessionModels()
            }
        } catch {
            throw provider.normalizeError(error)
        }
        guard let models, !models.options.isEmpty else {
            throw AIProviderError.invalidResponse(detail: "Antigravity listed no models.")
        }
    }
}
