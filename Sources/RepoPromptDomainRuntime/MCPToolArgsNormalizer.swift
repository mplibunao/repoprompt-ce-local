import Foundation
import MCP
import RepoPromptShared

// Generic MCP tool-call argument normalization.
// Handles JSON-string payloads, tool-name wrappers, hidden routing fields, and
// best-effort repairs for malformed edit replacement arguments.

// MARK: - Argument Normalization

/// Result of normalizing MCP tool call arguments
package enum MCPToolCallDeadlineEnvelopeState: Sendable, Equatable {
    case absent
    case valid(MCPToolCallDeadlineEnvelope)
    case invalid
}

package struct NormalizedArgs {
    /// Cleaned argument payload with hidden routing fields removed.
    package var payload: [String: Value]
    /// Extracted tab ID if present (for tab binding)
    package var tabID: UUID?
    /// Extracted window ID if present (for window routing)
    package var windowID: Int?
    /// Extracted logical context ID if present (canonical public binding handle)
    package var contextID: UUID?
    /// Extracted working directories if present (bind_context-only selector)
    package var workingDirs: [String]
    /// Authoritative direct call envelope state, removed before domain arguments are observed.
    package var executionEnvelopeState: MCPToolCallDeadlineEnvelopeState
    /// Whether caller requested raw JSON output (skip markdown formatting)
    package var rawJSON: Bool = false
    /// Warnings generated during normalization (e.g., unwrapped tool-name wrapper)
    package var warnings: [String]
}

package enum MCPToolCallDeadlineEnvelopeValueCodec {
    package static func encode(_ envelope: MCPToolCallDeadlineEnvelope) -> Value {
        var object: [String: Value] = [
            "kind": .string(envelope.kind.rawValue),
            "timeout_mode": .string(envelope.timeoutMode.rawValue)
        ]
        if let expiresAtUnixMilliseconds = envelope.expiresAtUnixMilliseconds {
            object["expires_at_unix_milliseconds"] = .int(Int(expiresAtUnixMilliseconds))
        }
        return .object(object)
    }

    package static func decode(_ value: Value) -> MCPToolCallDeadlineEnvelope? {
        guard let object = value.objectValue,
              let rawKind = object["kind"]?.stringValue,
              let kind = MCPToolCallDeadlineEnvelope.Kind(rawValue: rawKind)
        else { return nil }
        let timeoutMode: MCPToolCallDeadlineEnvelope.TimeoutMode
        if let rawTimeoutMode = object["timeout_mode"]?.stringValue {
            guard let decodedMode = MCPToolCallDeadlineEnvelope.TimeoutMode(rawValue: rawTimeoutMode) else {
                return nil
            }
            timeoutMode = decodedMode
        } else {
            timeoutMode = .ordinaryDefault
        }
        let expiresAt = object["expires_at_unix_milliseconds"]?.intValue.map(Int64.init)
        guard timeoutMode != .ordinaryDefault || expiresAt != nil else { return nil }
        return MCPToolCallDeadlineEnvelope(
            kind: kind,
            expiresAtUnixMilliseconds: expiresAt,
            timeoutMode: timeoutMode
        )
    }
}

/// Pure, stateless helpers for argument sanitization
package enum MCPToolArgsNormalizer {
    private static let replacementKeys: Set<String> = ["replace", "with", "content"]

    /// Normalize MCP tool call arguments by:
    /// 1. Decoding JSON wrappers and structured arguments
    /// 2. Unwrapping Codex-style "args" wrappers
    /// 3. Unwrapping tool-name wrappers (e.g., {"apply_edits": {...}})
    /// 4. Stripping hidden routing fields
    /// 5. Repairing malformed replacement keys
    package static func normalize(
        params: [String: Value]?,
        originalToolName: String,
        canonicalToolName: String
    ) -> NormalizedArgs {
        guard var raw = params else {
            return NormalizedArgs(
                payload: [:],
                tabID: nil,
                windowID: nil,
                contextID: nil,
                workingDirs: [],
                executionEnvelopeState: .absent,
                rawJSON: false,
                warnings: []
            )
        }

        var warnings: [String] = []
        let executionEnvelopeState: MCPToolCallDeadlineEnvelopeState = if let directValue = raw.removeValue(
            forKey: MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey
        ) {
            if let envelope = MCPToolCallDeadlineEnvelopeValueCodec.decode(directValue) {
                .valid(envelope)
            } else {
                .invalid
            }
        } else {
            .absent
        }

        // A file or prompt can itself be JSON. Decoding it would lose the original text.
        let properties = MCPDomainCanonicalToolDefinitions.definition(named: canonicalToolName)?
            .inputSchema.objectValue?["properties"]?.objectValue
        func isTextArgument(_ key: String) -> Bool {
            if canonicalToolName == MCPWindowToolName.applyEdits, replacementKeys.contains(key) {
                return true
            }
            // `agent_run` reads an encoded `response` the same way as before.
            if canonicalToolName == MCPWindowToolName.agentRun, key == "response" {
                return false
            }
            return properties?[key]?.objectValue?["type"] == .string("string")
        }

        // Case 1: Entire arguments payload is a single JSON string → treat it as the object
        if raw.count == 1, let (key, onlyVal) = raw.first, case let .string(s) = onlyVal,
           !isTextArgument(key),
           let obj = Value.objectFromJSONString(s)
        {
            raw = obj
        }

        // Case 2: Codex-style "args" is a JSON string → decode it
        if let v = raw["args"], case let .string(s) = v {
            if let obj = Value.objectFromJSONString(s) {
                raw["args"] = .object(obj)
            } else if let parsed = Value.fromJSONString(s) {
                // If it wasn't an object but still valid JSON (e.g. array), preserve it
                raw["args"] = parsed
            }
        }

        // Case 3: Decode structured arguments sent as JSON strings.
        for (k, v) in raw where !isTextArgument(k) {
            if case let .string(s) = v {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if (t.first == "{" && t.last == "}") || (t.first == "[" && t.last == "]") {
                    if let parsed = Value.fromJSONString(t) {
                        raw[k] = parsed
                    }
                }
            }
        }

        // Case 4: Unwrap tool-name nesting at top level
        let wrapperKeys = wrapperCandidateToolNames(
            originalToolName: originalToolName,
            canonicalToolName: canonicalToolName
        )
        let (unwrappedTop, didUnwrapTop) = unwrapToolNameNesting(
            in: raw,
            candidates: wrapperKeys,
            primaryTool: canonicalToolName
        )
        raw = unwrappedTop
        if didUnwrapTop {
            warnings.append("Unwrapped tool-name wrapper at top level")
        }

        // Case 5: Unwrap tool-name nesting inside "args" if present
        if let nested = argumentsUnderArgs(in: raw) {
            let (flatNested, didUnwrap) = unwrapToolNameNesting(
                in: nested,
                candidates: wrapperKeys,
                primaryTool: canonicalToolName
            )
            if didUnwrap {
                warnings.append("Unwrapped tool-name wrapper inside args")
                // Merge top-level siblings into the flattened nested object
                var merged = flatNested
                for (k, v) in raw where k != "args" && merged[k] == nil {
                    merged[k] = v
                }
                raw = merged
            } else {
                // No unwrap happened, just update the args value with decoded version
                raw["args"] = .object(flatNested)
            }
        }

        // In Codex format, the arguments are the object under "args". A tab or window named beside it counts like one
        // inside it, and the one inside goes first.
        if var nestedArgs = argumentsUnderArgs(in: raw) {
            for key in ["_tabID", "context_id", "_windowID"] where nestedArgs[key] == nil {
                nestedArgs[key] = raw[key]
            }
            raw = nestedArgs
        }

        // Wrappers cannot extend or disable a transport-level execution contract.
        raw.removeValue(forKey: MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey)

        // Case 6: Strip supported hidden routing fields and extract supported ones
        var extractedTabID: UUID?
        var extractedWindowID: Int?
        var extractedContextID: UUID?
        var extractedWorkingDirs: [String] = []
        var extractedRawJSON = false

        if let tabIDString = raw["_tabID"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           let tabID = UUID(uuidString: tabIDString)
        {
            extractedTabID = tabID
            raw.removeValue(forKey: "_tabID")
        }

        if let windowIDValue = raw.removeValue(forKey: "_windowID") {
            extractedWindowID = windowIDValue.intValue ?? windowIDValue.stringValue.flatMap { Int($0) }
        }

        if let rawValue = raw.removeValue(forKey: "_rawJSON"), let rawJSON = parseBool(rawValue) {
            extractedRawJSON = rawJSON
        }

        if let contextIDString = raw["context_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           let contextID = UUID(uuidString: contextIDString)
        {
            extractedContextID = contextID
            raw.removeValue(forKey: "context_id")
        }

        if canonicalToolName == "bind_context", let workingDirsValue = raw.removeValue(forKey: "working_dirs") {
            extractedWorkingDirs = parseWorkingDirs(from: workingDirsValue)
        }

        return NormalizedArgs(
            payload: raw,
            tabID: extractedTabID,
            windowID: extractedWindowID,
            contextID: extractedContextID,
            workingDirs: extractedWorkingDirs,
            executionEnvelopeState: executionEnvelopeState,
            rawJSON: extractedRawJSON,
            warnings: warnings
        )
    }

    /// Repair malformed edit arguments where replacement text became a property name
    /// Example: {"search": "...", "\tprivate func...": "..."} → {"search": "...", "replace": "..."}
    package static func repairMalformedReplacement(in args: [String: Value]) -> (repaired: [String: Value], didRepair: Bool) {
        // Try standard replacement keys first
        for key in replacementKeys {
            if args[key]?.stringValue != nil {
                return (args, false) // Already has valid replacement key
            }
        }

        // Look for orphan entries that might be malformed replacement keys
        let ignoredKeys: Set<String> = Set(["search", "all", "path", "verbose"]).union(replacementKeys)
        let orphanEntries = args.filter { !ignoredKeys.contains($0.key) }

        if orphanEntries.count == 1,
           let lone = orphanEntries.first,
           let orphanValue = lone.value.stringValue,
           lone.key.contains(where: { $0.isWhitespace || $0 == ":" || $0 == "\\" || $0.isNewline || $0 == "\t" || $0 == "\"" || $0 == "/" })
        {
            // Found a malformed key - repair it
            var repaired = args
            repaired.removeValue(forKey: lone.key)
            repaired["replace"] = .string(orphanValue)
            return (repaired, true)
        }

        return (args, false)
    }

    /// Every tab and window that a call names, wherever `normalize` could look: at the top, under the tool's name, and
    /// in "args" at any depth, as an object or as its JSON text. Null and blank name nothing. A text that isn't a tab ID
    /// is `nil`. The answer doesn't depend on which of them `normalize` would choose.
    package static func namedPlaces(
        in arguments: [String: Value],
        toolNames: [String]
    ) -> (tabIDs: [UUID?], windowIDs: [Int]) {
        func trimmedText(_ value: Value?) -> String? {
            value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var open = [arguments]
        // A single text can hold all arguments.
        let values = arguments.filter { $0.key != MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey }.values
        if values.count == 1, let only = values.first, only.stringValue != nil, let object = decodedObject(only) {
            open.append(object)
        }
        var tabIDs: [UUID?] = []
        var windowIDs: [Int] = []
        while let object = open.popLast() {
            for key in ["_tabID", "context_id"] {
                if let text = trimmedText(object[key]), !text.isEmpty { tabIDs.append(UUID(uuidString: text)) }
            }
            if let windowID = object["_windowID"]?.intValue ?? trimmedText(object["_windowID"]).flatMap({ Int($0) }) {
                windowIDs.append(windowID)
            }
            open += Set(["args"] + toolNames).compactMap { object[$0].flatMap(decodedObject) }
        }
        return (tabIDs, windowIDs)
    }

    // MARK: - Private Helpers

    /// The object under "args", which can come as JSON text.
    private static func argumentsUnderArgs(in arguments: [String: Value]) -> [String: Value]? {
        arguments["args"].flatMap { $0.objectValue ?? $0.stringValue.flatMap(Value.objectFromJSONString) }
    }

    /// The object that a value holds, also as JSON text that was encoded more than once.
    private static func decodedObject(_ value: Value) -> [String: Value]? {
        if let object = value.objectValue { return object }
        return value.stringValue.flatMap(Value.fromJSONString).flatMap(decodedObject)
    }

    private static func wrapperCandidateToolNames(
        originalToolName: String,
        canonicalToolName: String
    ) -> [String] {
        let candidates = [originalToolName, canonicalToolName]
        return candidates.reduce(into: [String]()) { partial, candidate in
            guard !partial.contains(candidate) else { return }
            partial.append(candidate)
        }
    }

    private static func parseBool(_ value: Value) -> Bool? {
        switch value {
        case let .bool(b):
            return b
        case let .int(i):
            return i != 0
        case let .double(d):
            return d != 0
        case let .string(s):
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch t {
            case "1", "true", "yes", "y", "on":
                return true
            case "0", "false", "no", "n", "off":
                return false
            default:
                return nil
            }
        default:
            return nil
        }
    }

    private static func parseWorkingDirs(from value: Value) -> [String] {
        switch value {
        case let .array(arr):
            arr.compactMap {
                $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
        case let .string(raw):
            raw
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        default:
            []
        }
    }

    private static func allowedSiblingKeys(for tool: String) -> Set<String> {
        let common: Set = [
            "_tabID", "_windowID", "_rawJSON", MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey,
            "context_id", "path", "verbose", "args", "operation_id"
        ]
        switch tool {
        case "bind_context":
            return common.union(["op", "window_id", "working_dirs", "create_if_missing", "tab_name"])
        case "apply_edits":
            return common.union(["rewrite", "search", "replace", "all", "replace_all", "edits", "with", "content", "on_missing"])
        case "read_file":
            return common.union(["start_line", "offset", "limit"])
        case "file_search":
            return common.union([
                "pattern", "regex", "mode", "context_lines", "count_only", "max_results",
                "whole_word", "filter"
            ])
        case "get_code_structure":
            return common.union(["paths", "expand", "depth", "signatures", "size"])
        default:
            return common // conservative fallback
        }
    }

    private static func unwrapToolNameNesting(
        in obj: [String: Value],
        candidates: [String],
        primaryTool: String
    ) -> (flattened: [String: Value], didUnwrap: Bool) {
        var result = obj
        var changed = false

        outer: while true {
            var didOne = false
            for key in candidates {
                guard let v = result[key] else { continue }

                var inner: [String: Value]?
                if let o = v.objectValue {
                    inner = o
                } else if let s = v.stringValue, let parsed = Value.objectFromJSONString(s) {
                    inner = parsed
                }
                guard let innerObj = inner else { continue }

                let siblings = Set(result.keys).subtracting([key])
                let allowed = allowedSiblingKeys(for: primaryTool).union(innerObj.keys)
                guard siblings.isSubset(of: allowed) else { continue }

                // Merge with precedence: inner overrides siblings
                var merged = innerObj
                for sk in siblings where merged[sk] == nil {
                    merged[sk] = result[sk]
                }

                result = merged
                didOne = true
                changed = true
                break
            }
            if !didOne { break outer }
        }

        return (result, changed)
    }
}
