import Foundation

enum AgentOracleAuthoritativeChatIDPolicy {
    static func extract(fromSerializedJSON json: String?) -> String? {
        guard let json else { return nil }
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        else { return nil }
        return extract(fromRootObject: object)
    }

    static func extract(fromRootObject object: [String: Any]) -> String? {
        // Each Oracle of a group has its own chat, and the ID beside their list opens the group.
        let otherFields = object.filter { $0.key != "chat_id" && $0.key != "oracle_results" }
        guard !containsChatID(in: otherFields),
              let chatID = object["chat_id"] as? String
        else { return nil }
        let trimmed = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func allowsLatestFallback(fromSerializedJSON json: String?) -> Bool {
        guard let json else { return false }
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        else { return false }
        return !containsChatID(in: object)
    }

    private static func containsChatID(in value: Any) -> Bool {
        if let dictionary = value as? [String: Any] {
            for (key, nested) in dictionary {
                if key == "chat_id" || key == "chatID" {
                    return true
                }
                if containsChatID(in: nested) {
                    return true
                }
            }
        } else if let array = value as? [Any] {
            return array.contains { containsChatID(in: $0) }
        }
        return false
    }
}
