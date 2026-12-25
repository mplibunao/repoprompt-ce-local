import Foundation
@testable import RepoPromptApp
import XCTest

final class CodexOverridesTests: XCTestCase {
    func testTurningSubagentsOffSendsAgentsAndV2FlagsInLaunchArgsAndThreadConfig() {
        let policy = CodexOverrides.ToolPolicy(
            toolOutputTokenLimit: 1000,
            shellToolEnabled: nil,
            webSearchRequestEnabled: nil,
            multiAgentEnabled: false,
            modelReasoningSummary: nil
        )

        let args = CodexOverrides.cliConfigArgs(toolPolicy: policy)
        let config = CodexOverrides.appServerConfigMap(toolPolicy: policy)

        func hasConfigArg(_ entry: String) -> Bool {
            zip(args, args.dropFirst()).contains { $0 == "-c" && $1 == entry }
        }
        XCTAssertTrue(hasConfigArg("agents.enabled=false"))
        XCTAssertTrue(hasConfigArg("features.multi_agent_v2=false"))
        XCTAssertFalse(args.contains { $0.hasPrefix("features.multi_agent=") })

        XCTAssertEqual(config["agents.enabled"] as? Bool, false)
        XCTAssertEqual(config["features.multi_agent_v2"] as? Bool, false)
        XCTAssertNil(config["features.multi_agent"])
    }
}
