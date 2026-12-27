import Foundation
import JSONSchema
import MCP
import Ontology
import RepoPromptDomainRuntime

@MainActor
final class MCPOracleToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .oracle

    private let runtime: MCPAppToolBinder
    private let dependencies: MCPAppPhysicalCapabilityAdapters.Execution

    init(runtime: MCPAppToolBinder, execution: MCPAppPhysicalCapabilityAdapters.Execution) {
        self.runtime = runtime
        dependencies = execution
    }

    func buildTools() -> [Tool] {
        [
            oracleUtilsTool(),
            askOracleTool(),
            oracleSendTool()
        ]
    }

    private func oracleUtilsTool() -> Tool {
        runtime.tool(
            name: MCPWindowToolName.oracleUtils,
            freshnessPolicy: .none,
            description: MCPOracleSendPropertyDescriptions.utilityDescription,
            inputSchema: .object(
                properties: [
                    "op": .string(description: MCPOracleSendPropertyDescriptions.utilityOperation, enum: ["models", "sessions"]),
                    "limit": .integer(description: "Maximum sessions to return for the sessions operation"),
                    "scope": .string(description: "Filter scope: 'workspace' (default) or 'tab'. Auto-inferred when context_id is provided."),
                    "context_id": .string(description: "Context UUID to filter to a specific context's sessions. Use bind_context op=list to discover values.")
                ],
                required: ["op"]
            )
        ) { [dependencies] _, args in
            try await dependencies.executeOracleUtils(args)
        }
    }

    private func askOracleTool() -> Tool {
        runtime.tool(
            name: MCPWindowToolName.askOracle,
            freshnessPolicy: .providerManaged,
            description: """
            Agent-mode oracle send/continue tool.

            Use this to start or continue an oracle conversation in `chat`, `plan`, or `review` mode for the current agent tab.

            Pass `export_response: true` to write the response to a shareable file and get back shareable `oracle_export_path` / `oracle_export_instruction` values. To hand the export to a child agent, include `oracle_export_path` inside the `message` (or `messages`) you send on your next delegation call; your system prompt names the specific delegation tool available to you.

            Use `oracle_chat_log` after compaction to recover recent oracle messages.

            \(MCPOracleSendPropertyDescriptions.group)
            """,
            annotations: .repoPromptLocalEphemeralState,
            inputSchema: .object(
                properties: [
                    "message": .string(
                        description: "Your message to send",
                        minLength: 1
                    ),
                    "mode": .string(
                        description: "Operation mode",
                        default: "chat",
                        enum: ["chat", "plan", "review"]
                    ),
                    "chat_id": .string(
                        description: MCPOracleSendPropertyDescriptions.agentChatID
                    ),
                    "new_chat": .boolean(
                        description: MCPOracleSendPropertyDescriptions.newChat
                    ),
                    "additional_oracles": .array(
                        description: MCPOracleSendPropertyDescriptions.additionalOracles,
                        items: .string(), maxItems: OracleRosterContract.maximumAdditionalCount
                    ),
                    "export_response": .boolean(
                        description: MCPOracleSendPropertyDescriptions.exportResponse
                    )
                ],
                required: ["message"]
            )
        ) { [dependencies] _, args in
            try await dependencies.executeAskOracle(args)
        }
    }

    private func oracleSendTool() -> Tool {
        runtime.tool(
            name: MCPWindowToolName.oracleSend,
            freshnessPolicy: .providerManaged,
            description: """
            Consult a second AI for planning, review, or questions.

            Use this to start or continue an oracle conversation in `chat`, `plan`, or `review` mode.
            Use `oracle_utils` for passive helpers like models and sessions.

            Pass `export_response: true` to write the response to a shareable file and get back shareable `oracle_export_path` / `oracle_export_instruction` values. To hand the export to a child agent, include `oracle_export_path` inside the `message` (or `messages`) you send on your next delegation call; your system prompt names the specific delegation tool available to you.

            Build context first with file reads, `manage_selection`, or `workspace_context`.

            \(MCPOracleSendPropertyDescriptions.group)
            """,
            annotations: .repoPromptLocalEphemeralState,
            inputSchema: .object(
                properties: [
                    "message": .string(
                        description: "Your message to send",
                        minLength: 1
                    ),
                    "mode": .string(
                        description: "Operation mode",
                        default: "chat",
                        enum: ["chat", "plan", "review"]
                    ),
                    "chat_id": .string(
                        description: MCPOracleSendPropertyDescriptions.chatID
                    ),
                    "new_chat": .boolean(
                        description: MCPOracleSendPropertyDescriptions.newChat
                    ),
                    "model": .string(
                        description: "Model preset ID or name override"
                    ),
                    "additional_oracles": .array(
                        description: MCPOracleSendPropertyDescriptions.additionalOracles,
                        items: .string(), maxItems: OracleRosterContract.maximumAdditionalCount
                    ),
                    "export_response": .boolean(
                        description: MCPOracleSendPropertyDescriptions.exportResponse
                    )
                ],
                required: ["message"]
            )
        ) { [dependencies] _, args in
            try await dependencies.executeOracleSend(args)
        }
    }

    func executeDomainOracleChatLog(
        context _: DomainReadInvocationContext,
        args: [String: Value]
    ) async throws -> Value {
        try await dependencies.executeOracleChatLog(args)
    }
}
