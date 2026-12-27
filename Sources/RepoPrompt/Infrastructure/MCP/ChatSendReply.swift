import Foundation
import MCP // for Value
import RepoPromptDomainRuntime

struct ChatSendReply: Codable {
    let chatId: UUID
    let shortId: String
    let mode: String
    let response: String?
    let errors: [String]?
    var oracleGroup: OracleGroupResult?
    var reducedToPrimaryForInactiveWorkspace = false

    private enum CodingKeys: String, CodingKey {
        case chatId, shortId, mode, response, errors, oracleGroup
    }

    func toMCPValue() -> Value {
        var obj: [String: Value] = [
            "chat_id": .string(shortId), // Only expose short ID
            "mode": .string(mode)
        ]
        if let oracleGroup {
            obj.merge(OracleGroupMCPCodec.groupFields(oracleGroup)) { _, groupValue in groupValue }
        } else if let r = response {
            obj["response"] = .string(r)
        }
        if let e = errors {
            obj["errors"] = .array(e.map { .string($0) })
        }

        return .object(obj)
    }
}
