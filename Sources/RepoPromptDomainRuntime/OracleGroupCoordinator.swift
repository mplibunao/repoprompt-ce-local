import Foundation

/// What a lane's operation throws when it can say why the lane failed.
package typealias OracleLaneFailure = OracleLaneError

package enum OracleGroupCoordinator {
    /// Runs the lanes concurrently and returns their results in lane order. A lane cancelled before
    /// it starts skips `operation` and still gets a result.
    ///
    /// Throws `OracleGroupContractError.invalidLanes`, before any lane starts, when the lanes aren't a
    /// valid group. After that, whatever a lane throws becomes that lane's result.
    ///
    /// Cancelling the calling task doesn't stop a provider, because this module can't reach one. The
    /// caller stops them, and `run` returns once every operation has ended.
    package static func run(
        groupID: UUID,
        lanes: [OracleLane],
        operation: @escaping @Sendable (OracleLane) async throws -> String?
    ) async throws -> OracleGroupResult {
        guard OracleRosterContract.isGroup(lanes.map { ($0.laneIndex, $0.chatID) }) else {
            throw OracleGroupContractError.invalidLanes
        }
        let results = await withTaskGroup(of: OracleLaneResult.self) { group in
            for lane in lanes {
                group.addTask { await runLane(lane, operation: operation) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        return try OracleGroupResult(
            groupID: groupID,
            oracleResults: results.sorted { $0.laneIndex < $1.laneIndex }
        )
    }

    private static func runLane(
        _ lane: OracleLane,
        operation: @Sendable (OracleLane) async throws -> String?
    ) async -> OracleLaneResult {
        let error: OracleLaneError
        do {
            try Task.checkCancellation()
            if let answered = try await OracleLaneResult(lane: lane, response: operation(lane)) {
                return answered
            }
            error = OracleLaneError(code: .emptyResponse, message: "Oracle lane returned an empty response.")
        } catch let failure as OracleLaneFailure {
            error = failure
        } catch is CancellationError {
            error = cancelled()
        } catch let failure {
            error = OracleLaneError(code: .providerFailed, message: String(failure.localizedDescription.prefix(512)))
        }
        // A provider read that a cancellation cuts off can end as an empty answer or a provider error.
        return OracleLaneResult(
            lane: lane,
            error: Task.isCancelled ? cancelled(partialResponse: error.partialResponse) : error
        )
    }

    private static func cancelled(partialResponse: String? = nil) -> OracleLaneError {
        OracleLaneError(code: .cancelled, message: "Oracle lane was cancelled.", partialResponse: partialResponse)
    }
}
