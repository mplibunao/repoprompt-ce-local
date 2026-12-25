@testable import RepoPromptApp
import XCTest

final class AgentCodexModelRegistryCacheTests: XCTestCase {
    /// The settings page reads `AgentModelCatalog.options(for: .codexExec)` many times per redraw on the main
    /// thread. The static options are rebuilt on every call, so a key that never matches would bring the freeze
    /// back while every returned value stayed correct.
    func testUnchangedModelListReusesTheFinishedOptions() {
        let state = CodexDiscoveryTestState.capture()
        defer { state.restore() }
        CodexDiscoveryTestState.setDiscoveredModels(CodexDiscoveryTestState.gpt62Models())

        let first = AgentModelCatalog.options(for: .codexExec)
        let second = AgentModelCatalog.options(for: .codexExec)

        XCTAssertFalse(first.isEmpty)
        // Both arrays are alive here, and a list built again has its own storage, so one address means one list.
        first.withUnsafeBufferPointer { firstBuffer in
            second.withUnsafeBufferPointer { secondBuffer in
                XCTAssertEqual(
                    firstBuffer.baseAddress,
                    secondBuffer.baseAddress,
                    "the second lookup returned a different list instead of the finished one"
                )
            }
        }
    }

    func testFinishedOptionsAreReusedOnlyForTheSameInputs() {
        let registry = AgentCodexModelRegistry()
        let original = remoteModel(displayName: "Alpha", description: "First description", isDefault: true)
        let relabeled = remoteModel(displayName: "Alpha Updated", description: "Second description", isDefault: false)
        let staticSol = staticOption(displayName: "Static Sol Low")
        let renamedStaticSol = staticOption(displayName: "Static Sol Low Renamed")

        // The registry merges static options into a list whose records lack the recommended defaults, so the
        // static row appears beside the discovered one.
        func assertRows(
            of model: CodexAppServerClient.RemoteModel,
            with option: AgentModelOption,
            _ label: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let options = registry.resolvedOptions(staticOptions: [option], preferredLiveModels: [model])
            let discovered = options.first { $0.rawValue == model.id }
            let fallback = options.first { $0.rawValue == option.rawValue }
            XCTAssertEqual(discovered?.displayName, model.displayName, "\(label): label", file: file, line: line)
            XCTAssertEqual(discovered?.description, model.description, "\(label): description", file: file, line: line)
            XCTAssertEqual(discovered?.isProviderDefault, model.isDefault, "\(label): default flag", file: file, line: line)
            XCTAssertEqual(fallback?.displayName, option.displayName, "\(label): static label", file: file, line: line)
        }

        assertRows(of: original, with: staticSol, "first input")
        assertRows(
            of: relabeled,
            with: staticSol,
            "same model ID with a new label, description, and default flag"
        )
        assertRows(of: relabeled, with: renamedStaticSol, "same records with a renamed static option")
        assertRows(of: original, with: staticSol, "first input again")

        let throughUltra = CodexDiscoveryTestState.remoteModel(
            "gpt-6-astra",
            efforts: ["low", "ultra"],
            defaultEffort: "low"
        )
        let throughHigh = CodexDiscoveryTestState.remoteModel(
            "gpt-6-astra",
            efforts: ["low", "high"],
            defaultEffort: "low"
        )
        let ultraRows: Set = ["gpt-6-astra-ultra", "gpt-6-astra-fast-ultra"]
        let highRows: Set = ["gpt-6-astra-high", "gpt-6-astra-fast-high"]

        // Only these rows depend on the advertised efforts.
        func effortRows(of model: CodexAppServerClient.RemoteModel) -> Set<String> {
            let options = registry.resolvedOptions(staticOptions: [staticSol], preferredLiveModels: [model])
            return Set(options.map(\.rawValue)).intersection(ultraRows.union(highRows))
        }

        XCTAssertEqual(effortRows(of: throughUltra), ultraRows, "model that advertises Ultra")
        XCTAssertEqual(
            effortRows(of: throughHigh),
            highRows,
            "same model ID, label, and default with a different effort"
        )
        XCTAssertEqual(effortRows(of: throughUltra), ultraRows, "model that advertises Ultra again")
    }

    private func remoteModel(
        displayName: String,
        description: String,
        isDefault: Bool
    ) -> CodexAppServerClient.RemoteModel {
        CodexAppServerClient.RemoteModel(
            id: "future-alpha",
            model: "future-alpha",
            displayName: displayName,
            description: description,
            isDefault: isDefault,
            supportedReasoningEfforts: [],
            defaultReasoningEffort: nil
        )
    }

    private func staticOption(displayName: String) -> AgentModelOption {
        AgentModelOption(
            rawValue: "gpt-5.6-sol-low",
            displayName: displayName,
            description: nil,
            isPlaceholderDefault: false,
            isProviderDefault: false
        )
    }
}
