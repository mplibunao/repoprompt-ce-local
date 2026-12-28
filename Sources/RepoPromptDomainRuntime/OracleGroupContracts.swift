import Foundation
import MCP

package enum OracleGroupContractError: Error, LocalizedError, Equatable {
    case invalidLanes
    case invalidLaneResult(Int)
    case invalidGroupResult

    package var errorDescription: String? {
        switch self {
        case .invalidLanes:
            "An Oracle group needs two to five lanes, numbered in order from 0, each with its own chat ID."
        case let .invalidLaneResult(index):
            "Oracle lane \(index) has an invalid role, status, or payload."
        case .invalidGroupResult:
            "An Oracle group result's count and status must match its lanes."
        }
    }
}

package enum OracleRosterContract {
    package static let maximumAdditionalCount = 4
    /// A request to one Oracle is an ordinary request, so a group starts at two lanes.
    package static let groupLaneCounts = 2 ... (1 + maximumAdditionalCount)

    package static func parseAdditionalOracles(_ value: Value?) throws -> [String]? {
        guard let value, !value.isNull else { return nil }
        guard case let .array(items) = value, items.count <= maximumAdditionalCount else {
            throw MCPError.invalidParams("additional_oracles must be an array of model IDs (at most four).")
        }
        return try items.map { item in
            guard case let .string(id) = item else {
                throw MCPError.invalidParams("additional_oracles must be an array of model IDs.")
            }
            return id
        }
    }

    package static func choices(in configured: [String]) -> [(id: String, label: String)] {
        var seen = Set<String>()
        return configured.compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return (id, "\(id) (\(configured.count { $0 == id }))")
        }
    }

    /// The switch in Settings turns the whole list off, so a request can't name any of it.
    package static func selectAdditionalOracles(
        _ requested: [String]?, from configured: [String], enabled: Bool
    ) throws -> [String] {
        guard enabled else {
            if requested?.isEmpty == false {
                throw MCPError.invalidParams(
                    "The additional Oracles are switched off in Settings (Agent Models). Omit additional_oracles or pass [] to ask only the primary Oracle."
                )
            }
            return []
        }
        guard let requested else { return configured }
        var selected = Set<String>()
        for id in requested {
            let known = configured.contains(id)
            guard known, selected.insert(id).inserted else {
                let choices = choices(in: configured).map(\.label)
                throw MCPError.invalidParams(
                    "\(known ? "Repeated" : "Unknown") additional_oracles ID '\(id)'. Valid IDs (counts): \(choices.isEmpty ? "none" : choices.joined(separator: ", "))."
                )
            }
        }
        return configured.filter(selected.contains)
    }

    package static func displayLabel(laneIndex: Int) -> String {
        "Oracle \(laneIndex + 1)"
    }

    /// Chat IDs are compared trimmed, because looking a chat up by its ID trims it too.
    package static func isGroup(_ lanes: [(laneIndex: Int, chatID: String)]) -> Bool {
        let distinctChatIDs = Set(lanes.map { $0.chatID.trimmingCharacters(in: .whitespacesAndNewlines) })
        return groupLaneCounts.contains(lanes.count)
            && lanes.map(\.laneIndex) == Array(lanes.indices)
            && distinctChatIDs.count == lanes.count
            && !distinctChatIDs.contains("")
    }
}

/// One Oracle in a group. Two lanes can use the same model, so only the chat ID tells them apart.
package struct OracleLane: Equatable, Sendable {
    package let laneIndex: Int
    /// The short chat ID that replies show.
    package let chatID: String
    package let providerID: String?
    package let modelID: String

    package init(laneIndex: Int, chatID: String, providerID: String? = nil, modelID: String) {
        self.laneIndex = laneIndex
        self.chatID = chatID
        self.providerID = providerID
        self.modelID = modelID
    }
}

package enum OracleLaneRole: String, Codable, Sendable {
    case primary
    case additional
}

package enum OracleLaneResultStatus: String, Codable, Sendable {
    case completed
    case failed
    case cancelled
}

package enum OracleLaneErrorCode: String, Codable, Sendable {
    case modelUnavailable = "model_unavailable"
    case emptyResponse = "empty_response"
    case timeout
    case providerFailed = "provider_failed"
    case cancelled
}

package struct OracleLaneError: Decodable, Equatable, LocalizedError, Sendable {
    package let code: OracleLaneErrorCode
    package let message: String
    /// The last text the lane had. It is kept here because a `response` always means a finished answer.
    package let partialResponse: String?

    package var hasReadablePartialResponse: Bool {
        nonBlank(partialResponse) != nil
    }

    package var errorDescription: String? {
        message
    }

    package init(code: OracleLaneErrorCode, message: String, partialResponse: String? = nil) {
        self.code = code
        self.message = nonBlank(message) ?? "Oracle lane failed."
        self.partialResponse = partialResponse
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case partialResponse = "partial_response"
    }
}

/// How one lane ended: a finished answer in `response`, or an `error`, never both.
package struct OracleLaneResult: Decodable, Equatable, Sendable {
    package let laneIndex: Int
    package let chatID: String
    package let providerID: String?
    package let modelID: String
    package let response: String?
    package let error: OracleLaneError?

    package var role: OracleLaneRole {
        laneIndex == 0 ? .primary : .additional
    }

    package var status: OracleLaneResultStatus {
        guard let error else { return .completed }
        return error.code == .cancelled ? .cancelled : .failed
    }

    /// Returns `nil` for a missing or blank response, which isn't an answer.
    package init?(lane: OracleLane, response: String?) {
        guard let response = nonBlank(response) else { return nil }
        self.init(lane: lane, response: response, error: nil)
    }

    package init(lane: OracleLane, error: OracleLaneError) {
        self.init(lane: lane, response: nil, error: error)
    }

    private init(lane: OracleLane, response: String?, error: OracleLaneError?) {
        laneIndex = lane.laneIndex
        chatID = lane.chatID
        providerID = lane.providerID
        modelID = lane.modelID
        self.response = response
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case laneIndex = "lane_index"
        case role
        case chatID = "chat_id"
        case providerID = "provider_id"
        case modelID = "model_id"
        case status
        case response
        case error
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lane = try OracleLane(
            laneIndex: container.decode(Int.self, forKey: .laneIndex),
            chatID: container.decode(String.self, forKey: .chatID),
            providerID: container.decodeIfPresent(String.self, forKey: .providerID),
            modelID: container.decode(String.self, forKey: .modelID)
        )
        try self.init(
            lane: lane,
            response: container.decodeIfPresent(String.self, forKey: .response),
            error: container.decodeIfPresent(OracleLaneError.self, forKey: .error)
        )
        guard (error == nil) ? nonBlank(response) != nil : response == nil,
              try container.decode(OracleLaneRole.self, forKey: .role) == role,
              try container.decode(OracleLaneResultStatus.self, forKey: .status) == status
        else {
            throw OracleGroupContractError.invalidLaneResult(laneIndex)
        }
    }
}

package enum OracleGroupStatus: String, Codable, Sendable {
    case completed
    case partialFailure = "partial_failure"
    case failed
}

package struct OracleGroupWarning: Decodable, Equatable, Sendable {
    package let code: String
    package let message: String

    package init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

package struct OracleGroupResult: Codable, Equatable, Sendable {
    package let groupID: UUID
    package let oracleResults: [OracleLaneResult]
    /// Notes for the caller, such as a result that couldn't be saved. They never change `status`.
    package var warnings: [OracleGroupWarning]

    package var oracleCount: Int {
        oracleResults.count
    }

    package var primary: OracleLaneResult {
        oracleResults[0]
    }

    package var status: OracleGroupStatus {
        guard primary.status == .completed else { return .failed }
        return oracleResults.allSatisfy { $0.status == .completed } ? .completed : .partialFailure
    }

    package init(groupID: UUID, oracleResults: [OracleLaneResult], warnings: [OracleGroupWarning] = []) throws {
        guard OracleRosterContract.isGroup(oracleResults.map { ($0.laneIndex, $0.chatID) }) else {
            throw OracleGroupContractError.invalidLanes
        }
        self.groupID = groupID
        self.oracleResults = oracleResults
        self.warnings = warnings
    }

    private enum CodingKeys: String, CodingKey {
        case groupID = "oracle_group_id"
        case status
        case oracleCount = "oracle_count"
        case oracleResults = "oracle_results"
        case warnings
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            groupID: container.decode(UUID.self, forKey: .groupID),
            oracleResults: container.decode([OracleLaneResult].self, forKey: .oracleResults),
            warnings: container.decodeIfPresent([OracleGroupWarning].self, forKey: .warnings) ?? []
        )
        guard try container.decode(Int.self, forKey: .oracleCount) == oracleCount,
              try container.decode(OracleGroupStatus.self, forKey: .status) == status
        else {
            throw OracleGroupContractError.invalidGroupResult
        }
    }

    package func encode(to encoder: Encoder) throws {
        try Value.object(OracleGroupMCPCodec.groupFields(self)).encode(to: encoder)
    }
}

/// The fields of a grouped reply. The top-level `chat_id` and `response` are the primary's, so a caller
/// that reads only `response` gets no answer when the primary has none.
package enum OracleGroupMCPCodec {
    package static func groupFields(_ result: OracleGroupResult) -> [String: Value] {
        var fields: [String: Value] = [
            "oracle_group_id": .string(result.groupID.uuidString),
            "chat_id": .string(result.primary.chatID),
            "status": .string(result.status.rawValue),
            "oracle_count": .int(result.oracleCount),
            "oracle_results": .array(result.oracleResults.map(laneValue))
        ]
        if let response = result.primary.response { fields["response"] = .string(response) }
        if !result.warnings.isEmpty {
            fields["warnings"] = .array(result.warnings.map {
                .object(["code": .string($0.code), "message": .string($0.message)])
            })
        }
        return fields
    }

    private static func laneValue(_ result: OracleLaneResult) -> Value {
        var fields: [String: Value] = [
            "lane_index": .int(result.laneIndex),
            "role": .string(result.role.rawValue),
            "chat_id": .string(result.chatID),
            "model_id": .string(result.modelID),
            "status": .string(result.status.rawValue)
        ]
        if let providerID = result.providerID { fields["provider_id"] = .string(providerID) }
        if let response = result.response { fields["response"] = .string(response) }
        if let error = result.error {
            var errorFields: [String: Value] = [
                "code": .string(error.code.rawValue),
                "message": .string(error.message)
            ]
            if let partialResponse = error.partialResponse {
                errorFields["partial_response"] = .string(partialResponse)
            }
            fields["error"] = .object(errorFields)
        }
        return .object(fields)
    }
}

private func nonBlank(_ text: String?) -> String? {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return text
}
