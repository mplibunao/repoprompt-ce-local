import Foundation

@MainActor
extension AgentModeViewModel {
    func syncRuntimeMetricsUIState() {
        #if DEBUG
            test_syncRuntimeMetricsCallCount += 1
        #endif
        let selection = currentTabID.flatMap { workspaceManager?.composeTabSnapshot(for: $0)?.selection }
        let summary = ui.runtimeMetrics.selectionSummary(for: selection)
        ui.runtimeMetrics.update(
            transcriptSnapshot: activeTranscriptAnalyticsSnapshot,
            codexUsage: contextUsage,
            liveSelectedFileCount: summary?.totalExplicitFileCount,
            liveSelectionSummary: summary,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw
        )
    }
}
