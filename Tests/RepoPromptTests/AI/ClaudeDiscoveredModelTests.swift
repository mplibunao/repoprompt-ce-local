import Combine
import Foundation
@testable import RepoPromptApp
import XCTest

/// Every store here reads and writes its own `UserDefaults` suite, never the user's saved list.
@MainActor
final class ClaudeDiscoveredModelTests: XCTestCase {
    /// Shaped like the list Claude Code 2.1.358 reported: five alias rows and no concrete row.
    private static let aliasOnlyJSON = """
    [
      {"value": "default", "resolvedModel": "claude-opus-5-6", "displayName": "Default (recommended)", "description": "Opus 5.6",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "opus", "resolvedModel": "claude-opus-5-6", "displayName": "Opus", "description": "Opus 5.6",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "fable", "resolvedModel": "claude-fable-5-2", "displayName": "Fable", "description": "Fable 5.2",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "sonnet", "resolvedModel": "claude-sonnet-5-6", "displayName": "Sonnet", "description": "Sonnet 5.6",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "haiku", "resolvedModel": "claude-haiku-5-5", "displayName": "Haiku", "description": "Haiku 5.5",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]}
    ]
    """

    private let storageKey = ClaudeDiscoveredModelStore.storageKey

    /// A one-model report for a made-up ID, so a test doesn't depend on which models the app ships.
    private static func unshippedReport(_ id: String) -> String {
        #"[{"value": "\#(id)", "supportedEffortLevels": ["high"]}]"#
    }

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "ClaudeDiscoveredModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    func testAliasOnlyReportAddsOnlyUnshippedModels() throws {
        let models = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: Self.aliasOnlyJSON))
        XCTAssertEqual(models.entries, [
            .init(id: "claude-haiku-5-5", displayName: "Haiku 5.5", description: "Haiku 5.5", efforts: [.low, .medium, .high, .xhigh, .max])
        ])
        XCTAssertEqual(models.aliasVersions, ["opus": "5.6", "fable": "5.2", "sonnet": "5.6", "haiku": "5.5"])
        XCTAssertEqual(models.displayName(forBaseModelRaw: "opus"), "Opus Latest (5.6)")
        XCTAssertNil(models.displayName(forBaseModelRaw: "opus[1m]"), "No opus[1m] row was reported")

        let crossFamily = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: #"[{"value": "opus", "resolvedModel": "claude-sonnet-5-5"}]"#))
        XCTAssertEqual(crossFamily, ClaudeDiscoveredModels(), "An alias that resolves to another family gets no version")
    }

    func testLastUsableListSurvivesBadReportsAndRelaunch() throws {
        let defaults = try makeDefaults()
        let store = ClaudeDiscoveredModelStore(defaults: defaults)
        XCTAssertEqual(store.models, ClaudeDiscoveredModels())
        XCTAssertNil(defaults.string(forKey: storageKey), "Reading must not write")

        let start = ContinuousClock.now
        store.accept(modelsJSON: Self.unshippedReport("claude-opus-9-0"), reportedAt: start)
        let expected = store.models
        XCTAssertEqual(expected.entries.map(\.id), ["claude-opus-9-0"])
        let saved = try XCTUnwrap(defaults.string(forKey: storageKey))

        let unusable = [
            "",
            "{}",
            "[]",
            "not json",
            #"[{"value": "opus", "displayName": "Opus"}]"#,
            #"[{"value": "glm-5.1"}]"#,
            #"[{"value": "claude-opus-9-9", "disabled": true}]"#
        ]
        for (offset, json) in unusable.enumerated() {
            store.accept(modelsJSON: json, reportedAt: start.advanced(by: .seconds(offset + 1)))
            XCTAssertEqual(store.models, expected, json)
        }
        XCTAssertEqual(defaults.string(forKey: storageKey), saved)
        XCTAssertEqual(ClaudeDiscoveredModelStore(defaults: defaults).models, expected, "A new process restores the saved list")

        defaults.set("not json", forKey: storageKey)
        XCTAssertEqual(ClaudeDiscoveredModelStore(defaults: defaults).models, ClaudeDiscoveredModels())
        XCTAssertEqual(defaults.string(forKey: storageKey), "not json", "Reading a malformed list must not rewrite it")
    }

    func testOlderReportCannotReplaceNewerList() throws {
        let defaults = try makeDefaults()
        let store = ClaudeDiscoveredModelStore(defaults: defaults)
        var sends = 0
        let subscription = store.changes.sink { sends += 1 }
        defer { subscription.cancel() }

        let older = Self.unshippedReport("claude-opus-9-0")
        let newer = Self.unshippedReport("claude-opus-9-1")
        let start = ContinuousClock.now
        store.accept(modelsJSON: older, reportedAt: start)
        store.accept(modelsJSON: newer, reportedAt: start.advanced(by: .seconds(2)))
        store.accept(modelsJSON: older, reportedAt: start)
        XCTAssertEqual(store.models.entries.map(\.id), ["claude-opus-9-1"], "A replayed old snapshot is ignored")

        store.accept(modelsJSON: newer, reportedAt: start.advanced(by: .seconds(4)))
        store.accept(modelsJSON: older, reportedAt: start.advanced(by: .seconds(3)))
        XCTAssertEqual(store.models.entries.map(\.id), ["claude-opus-9-1"], "An identical newer report still advances the receipt time")

        XCTAssertEqual(sends, 2, "Only the two reports that changed the list notify")
        XCTAssertEqual(ClaudeDiscoveredModelStore(defaults: defaults).models, store.models, "The saved list is the newest one")
    }
}
