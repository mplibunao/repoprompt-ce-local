import Foundation

/// Finds the `agy` program that the user installed.
struct AntigravityLaunchResolver: Sendable {
    private let environment: @Sendable () async -> [String: String]

    init(environment: @escaping @Sendable () async -> [String: String] = {
        await ProcessEnvironmentBuilder.build(
            ProcessEnvironmentRequest(purpose: .acpAgent(providerID: ACPProviderID.antigravity.rawValue))
        ).environment
    }) {
        self.environment = environment
    }

    /// Nil when no `agy` is installed. Throws when the only ones found can't be trusted, for example
    /// because another user could replace them.
    func resolve() async throws -> ExecutableFileIdentity? {
        let profile = CLILaunchProfiles.antigravity
        let folders = await CommandPathResolver.mergedPathComponents(
            environment: environment(),
            additionalPaths: profile.supplementalSearchPaths
        )
        var firstError: Error?
        for folder in folders where folder.hasPrefix("/") {
            let path = (folder as NSString).appendingPathComponent(profile.commandName)
            guard FileManager.default.isExecutableFile(atPath: path) else { continue }
            do {
                return try ExecutableFileIdentity.captureForTrustedPathLaunch(atPath: path)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError {
            throw firstError
        }
        return nil
    }
}
