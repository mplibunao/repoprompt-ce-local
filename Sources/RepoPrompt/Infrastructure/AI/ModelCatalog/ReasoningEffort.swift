import Foundation

public enum CodexReasoningEffort: String, CaseIterable, Codable, Sendable {
    case none
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max
    case ultra
    case persistent

    static let displayOrder: [CodexReasoningEffort] = [.none, .minimal, .low, .medium, .high, .xhigh, .max, .ultra, .persistent]

    static func parse(_ raw: String?) -> CodexReasoningEffort? {
        let normalized = raw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let normalized, !normalized.isEmpty else { return nil }
        switch normalized {
        case "none":
            return CodexReasoningEffort.none
        case "minimal":
            return .minimal
        case "low":
            return .low
        case "medium":
            return .medium
        case "high":
            return .high
        case "xhigh", "x-high":
            return .xhigh
        case "max", "maximum":
            return .max
        case "ultra":
            return .ultra
        case "persistent":
            return .persistent
        default:
            return nil
        }
    }

    /// These suffixes can also end a real model ID, such as `gpt-5.1-codex-max`, so a raw value
    /// splits on them only when discovery or a known model family supports the effort.
    var requiresKnownFamilySupport: Bool {
        switch self {
        case .max, .ultra, .persistent:
            true
        case .none, .minimal, .low, .medium, .high, .xhigh:
            false
        }
    }

    /// Persistent can keep one turn running for up to a day, so each chat chooses it for itself.
    /// Nothing carries it into another chat, a remembered effort, or a saved default. A run that
    /// names it, such as an `agent_run` with a `-persistent` model, still gets it.
    var isScopedToOneChat: Bool {
        self == .persistent
    }

    var displayName: String {
        switch self {
        case .none:
            "None"
        case .minimal:
            "Minimal"
        case .low:
            "Low"
        case .medium:
            "Medium"
        case .high:
            "High"
        case .xhigh:
            "XHigh"
        case .max:
            "Max"
        case .ultra:
            "Ultra"
        case .persistent:
            "Persistent"
        }
    }
}
