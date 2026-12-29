import Foundation

/// Agent-facing text delivered with a group's answers.
///
/// The app never merges the answers; the agent that receives them reconciles them with this guidance.
/// The end marker lets the agent notice a reply that its client cut.
package enum OracleGroupDeliveryContract {
    /// Heading the calling agent is asked to open its reconciled answer with.
    package static let reconciliationHeading = "**Oracle reconciliation**"

    package static let defaultReconciliationGuidance = """
    - Reconcile by evidence, not lane order, answer length, or model identity: check material single-lane and conflicting claims against the code, and report unresolved disagreements. A failed or partial lane is incomplete evidence.
    - Before synthesizing, inventory every material claim from every lane, including single-lane claims. Merge only exact duplicates, retaining all source lanes. Begin your answer with `\(reconciliationHeading)`, state how many lanes completed and name any that did not. For every inventory item, give its source lanes, checked evidence, and exactly one disposition: `accepted`, `rejected`, or `unresolved`. Never silently omit an item.
    """

    package struct Lane: Sendable {
        package let laneIndex: Int
        package let modelID: String
        package let chatID: String
        package let status: OracleLaneResultStatus
        package let isPartial: Bool

        package init(laneIndex: Int, modelID: String, chatID: String, status: OracleLaneResultStatus, isPartial: Bool) {
            self.laneIndex = laneIndex
            self.modelID = modelID
            self.chatID = chatID
            self.status = status
            self.isPartial = isPartial
        }
    }

    /// The first block of a grouped reply and of its export, placed before the lanes' answers.
    package static func preamble(lanes: [Lane], warnings: [OracleGroupWarning], includeReadEveryLane: Bool = true) -> String? {
        let count = lanes.count
        guard count > 1 else { return nil }
        let answeredCount = lanes.count { $0.status == .completed }
        var lines = [
            "**\(count) Oracles asked, \(answeredCount) answered**",
            "Each lane is one Oracle's separate answer to the same request. Lane order is not a ranking. A follow-up through any lane's chat ID goes to every lane. In Agent Mode, follow-ups and `oracle_chat_log` reads work only from the agent session that created these chats, in this tab.",
            includeReadEveryLane ? "- Read every lane through the last line (`\(endMarkerText(laneCount: count))`). If that line is missing, your client cut the reply. `oracle_chat_log`, where you have it, returns up to 8,000 characters of each answer; report any gap that remains. Do not start a follow-up just to retrieve prior text." : nil,
            defaultReconciliationGuidance,
            "",
            "Lanes (\(count)):"
        ].compactMap { $0 }
        let ordered = lanes.sorted { $0.laneIndex < $1.laneIndex }
        lines += ordered.map { lane in
            let role = lane.laneIndex == 0 ? " (primary)" : ""
            let partial = lane.isPartial ? " (partial)" : ""
            return "- \(OracleRosterContract.displayLabel(laneIndex: lane.laneIndex))\(role): `\(lane.modelID)`, \(lane.status.rawValue)\(partial), chat ID `\(lane.chatID)`"
        }
        if !warnings.isEmpty {
            lines.append("")
            lines += warnings.map(\.message)
        }
        return lines.joined(separator: "\n")
    }

    /// Final line of a delivered group; its absence signals truncation.
    package static func endMarker(laneCount: Int) -> String? {
        guard laneCount > 1 else { return nil }
        return endMarkerText(laneCount: laneCount)
    }

    private static func endMarkerText(laneCount: Int) -> String {
        "End of Oracle group: \(laneCount) lanes above."
    }

    /// Sentence appended to export read instructions for grouped exports.
    package static func exportReadingRequirement(laneCount: Int) -> String? {
        guard laneCount > 1 else { return nil }
        return "The file contains \(laneCount) independent Oracle lanes: read through the \"End of Oracle group\" marker, paging if needed, before relying on it."
    }
}
