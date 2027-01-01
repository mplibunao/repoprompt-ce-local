import Foundation
@testable import RepoPromptApp
import XCTest

/// Direct OpenAI, Azure OpenAI, Anthropic, and OpenRouter entries are verified only by these
/// deterministic checks (no live request runs), so each row pins the persisted UI raw, the wire
/// identity, and the effort the provider actually sends.
final class DirectModelCatalogRefreshTests: XCTestCase {
    private struct OpenAIRow {
        let model: AIModel
        let raw: String
        let wireModel: String
        let effort: String
        let displayName: String
    }

    private let openAIRows: [OpenAIRow] = [
        .init(model: .gpt63Astra, raw: "gpt-6.3-astra", wireModel: "gpt-6.3-astra", effort: "medium", displayName: "GPT-6.3 Astra Med"),
        .init(model: .gpt63AstraLow, raw: "gpt-6.3-astra-low", wireModel: "gpt-6.3-astra", effort: "low", displayName: "GPT-6.3 Astra Low"),
        .init(model: .gpt63AstraHigh, raw: "gpt-6.3-astra-high", wireModel: "gpt-6.3-astra", effort: "high", displayName: "GPT-6.3 Astra High"),
        .init(model: .gpt63AstraXHigh, raw: "gpt-6.3-astra-xhigh", wireModel: "gpt-6.3-astra", effort: "xhigh", displayName: "GPT-6.3 Astra XHigh"),
        .init(model: .gpt63AstraMax, raw: "gpt-6.3-astra-max", wireModel: "gpt-6.3-astra", effort: "max", displayName: "GPT-6.3 Astra Max"),
        .init(model: .gpt62Sol, raw: "gpt-6.2-sol", wireModel: "gpt-6.2-sol", effort: "medium", displayName: "GPT-6.2 Sol Med"),
        .init(model: .gpt62SolLow, raw: "gpt-6.2-sol-low", wireModel: "gpt-6.2-sol", effort: "low", displayName: "GPT-6.2 Sol Low"),
        .init(model: .gpt62SolHigh, raw: "gpt-6.2-sol-high", wireModel: "gpt-6.2-sol", effort: "high", displayName: "GPT-6.2 Sol High"),
        .init(model: .gpt62SolXHigh, raw: "gpt-6.2-sol-xhigh", wireModel: "gpt-6.2-sol", effort: "xhigh", displayName: "GPT-6.2 Sol XHigh"),
        .init(model: .gpt62SolMax, raw: "gpt-6.2-sol-max", wireModel: "gpt-6.2-sol", effort: "max", displayName: "GPT-6.2 Sol Max"),
        .init(model: .gpt62Astra, raw: "gpt-6.2-astra", wireModel: "gpt-6.2-astra", effort: "medium", displayName: "GPT-6.2 Astra Med"),
        .init(model: .gpt62AstraLow, raw: "gpt-6.2-astra-low", wireModel: "gpt-6.2-astra", effort: "low", displayName: "GPT-6.2 Astra Low"),
        .init(model: .gpt62AstraHigh, raw: "gpt-6.2-astra-high", wireModel: "gpt-6.2-astra", effort: "high", displayName: "GPT-6.2 Astra High"),
        .init(model: .gpt62AstraXHigh, raw: "gpt-6.2-astra-xhigh", wireModel: "gpt-6.2-astra", effort: "xhigh", displayName: "GPT-6.2 Astra XHigh"),
        .init(model: .gpt62AstraMax, raw: "gpt-6.2-astra-max", wireModel: "gpt-6.2-astra", effort: "max", displayName: "GPT-6.2 Astra Max"),
        .init(model: .gpt61Sol, raw: "gpt-6.1-sol", wireModel: "gpt-6.1-sol", effort: "medium", displayName: "GPT-6.1 Sol Med"),
        .init(model: .gpt61SolLow, raw: "gpt-6.1-sol-low", wireModel: "gpt-6.1-sol", effort: "low", displayName: "GPT-6.1 Sol Low"),
        .init(model: .gpt61SolHigh, raw: "gpt-6.1-sol-high", wireModel: "gpt-6.1-sol", effort: "high", displayName: "GPT-6.1 Sol High"),
        .init(model: .gpt61SolXHigh, raw: "gpt-6.1-sol-xhigh", wireModel: "gpt-6.1-sol", effort: "xhigh", displayName: "GPT-6.1 Sol XHigh"),
        .init(model: .gpt61SolMax, raw: "gpt-6.1-sol-max", wireModel: "gpt-6.1-sol", effort: "max", displayName: "GPT-6.1 Sol Max"),
        .init(model: .gpt6Astra, raw: "gpt-6-astra", wireModel: "gpt-6-astra", effort: "medium", displayName: "GPT-6 Astra Med"),
        .init(model: .gpt6AstraLow, raw: "gpt-6-astra-low", wireModel: "gpt-6-astra", effort: "low", displayName: "GPT-6 Astra Low"),
        .init(model: .gpt6AstraHigh, raw: "gpt-6-astra-high", wireModel: "gpt-6-astra", effort: "high", displayName: "GPT-6 Astra High"),
        .init(model: .gpt6AstraXHigh, raw: "gpt-6-astra-xhigh", wireModel: "gpt-6-astra", effort: "xhigh", displayName: "GPT-6 Astra XHigh"),
        .init(model: .gpt6AstraMax, raw: "gpt-6-astra-max", wireModel: "gpt-6-astra", effort: "max", displayName: "GPT-6 Astra Max"),
        .init(model: .gpt6Luna, raw: "gpt-6-luna", wireModel: "gpt-6-luna", effort: "medium", displayName: "GPT-6 Luna Med"),
        .init(model: .gpt6LunaLow, raw: "gpt-6-luna-low", wireModel: "gpt-6-luna", effort: "low", displayName: "GPT-6 Luna Low"),
        .init(model: .gpt6LunaHigh, raw: "gpt-6-luna-high", wireModel: "gpt-6-luna", effort: "high", displayName: "GPT-6 Luna High"),
        .init(model: .gpt6LunaXHigh, raw: "gpt-6-luna-xhigh", wireModel: "gpt-6-luna", effort: "xhigh", displayName: "GPT-6 Luna XHigh"),
        .init(model: .gpt6Sol, raw: "gpt-6-sol", wireModel: "gpt-6-sol", effort: "medium", displayName: "GPT-6 Sol Med")
    ]

    func testOpenAIRefreshVariantsRoundTripAndResolveWireEfforts() {
        let provider = OpenAIProvider(apiKey: "test-key")
        let message = AIMessage(systemPrompt: "system", userMessage: "user")
        let openAIModels = Set(AIModel.modelsForProvider(.openAI))

        for row in openAIRows {
            XCTAssertEqual(row.model.rawValue, row.raw)
            XCTAssertEqual(AIModel.fromModelName(row.raw), row.model, row.raw)
            XCTAssertTrue(openAIModels.contains(row.model), row.raw)
            XCTAssertEqual(row.model.providerType, .openAI, row.raw)
            XCTAssertEqual(row.model.displayName, row.displayName)
            XCTAssertTrue(row.model.usesResponsesAPI, row.raw)
            XCTAssertEqual(row.model.defaultReasoningEffort, row.effort, row.raw)

            // Production resolves the cap first and hands it to the builder; the builder must still
            // leave it to the API for first-party GPT-6 models.
            let resolvedMaxTokens = provider.resolvedResponseMaxTokens(for: row.model, override: nil)
            XCTAssertEqual(resolvedMaxTokens, 128_000, row.raw)
            // The suffixed UI raw must never reach the API as the model name.
            for stream in [false, true] {
                let parameters = provider.buildForegroundResponseParameters(message, model: row.model, maxTokens: resolvedMaxTokens, stream: stream)
                XCTAssertEqual(parameters.model, row.wireModel, row.raw)
                XCTAssertEqual(parameters.reasoning?.effort, row.effort, row.raw)
                XCTAssertNil(parameters.maxOutputTokens, "First-party GPT-6 requests leave the output cap to the API: \(row.raw)")
            }
        }

        // The direct effort set has no Medium raw, no Ultra or Persistent (Codex-only efforts), and no Luna Max.
        for raw in [
            "gpt-6.3-astra-ultra", "gpt-6.3-astra-persistent",
            "gpt-6.2-sol-medium", "gpt-6.2-astra-ultra",
            "gpt-6.1-sol-medium", "gpt-6.1-sol-ultra", "gpt-6-astra-ultra", "gpt-6-luna-max", "gpt-6-sol-high"
        ] {
            XCTAssertNil(AIModel.fromModelName(raw), raw)
        }

        // Saved custom raws keep their exact representation instead of becoming new built-ins.
        let savedReasoning = AIModel.fromModelName("openai_custom_reasoning_high__gpt-6-sol")
        XCTAssertEqual(savedReasoning, .openaiCustomReasoning(name: "gpt-6-sol", effort: .high))
        XCTAssertEqual(savedReasoning?.rawValue, "openai_custom_reasoning_high__gpt-6-sol")
        // The direct API has no Persistent effort, so that raw stays the generic custom model.
        XCTAssertEqual(
            AIModel.fromModelName("openai_custom_reasoning_persistent__x"),
            .openaiCustom(name: "reasoning_persistent__x")
        )
        XCTAssertEqual(AIModel.fromModelName("openai_custom_gpt-6.1-sol"), .openaiCustom(name: "gpt-6.1-sol"))
    }

    func testAzureRefreshVariantsPreserveDeploymentAndEffort() throws {
        let rowsByRaw = Dictionary(uniqueKeysWithValues: openAIRows.map { ($0.raw, $0) })
        let unconfigured = try azureProvider(models: [])

        // Generated catalog entries (offered as app-settings model candidates) carry an internal
        // marker; they must still reach the base-model deployment with the variant's effort.
        let generatedEntries = AIModel.allModels().filter { $0.providerType == .azure && rowsByRaw[$0.modelName] != nil }
        XCTAssertEqual(Set(generatedEntries.map(\.modelName)), Set(rowsByRaw.keys))
        for entry in generatedEntries {
            let row = try XCTUnwrap(rowsByRaw[entry.modelName])
            XCTAssertEqual(entry.rawValue, "azure_custom___azure_default__\(row.raw)")
            XCTAssertEqual(AIModel.fromModelName(entry.rawValue), entry)
            XCTAssertEqual(entry.displayName, "azure/\(row.displayName)")
            let route = try unconfigured.requestRoute(for: entry)
            assertRoute(route, deploymentID: row.wireModel, row: row)

            // Every request path resolves the cap from the route's base model; an explicit cap wins.
            XCTAssertEqual(unconfigured.resolvedMaxTokens(for: route.baseModel, override: nil), 128_000, row.raw)
            XCTAssertEqual(unconfigured.resolvedMaxTokens(for: row.model, override: nil), 128_000, row.raw)
            XCTAssertEqual(unconfigured.resolvedMaxTokens(for: route.baseModel, override: 4096), 4096, row.raw)
        }

        // Settings picker entries are built from the default deployment descriptors.
        let pickerEntries = AzureOpenAIProvider.prioritizedDeployments(from: AzureOpenAIProvider.defaultModelDescriptors)
            .map { AIModel.azureCustom(name: $0.id) }
            .filter { rowsByRaw[$0.modelName] != nil }
        XCTAssertEqual(Set(pickerEntries.map(\.modelName)), Set(rowsByRaw.keys))
        for entry in pickerEntries {
            let row = try XCTUnwrap(rowsByRaw[entry.modelName])
            XCTAssertEqual(entry.displayName, "azure/\(row.displayName)")
            try assertRoute(unconfigured.requestRoute(for: entry), deploymentID: row.wireModel, row: row)
        }

        // A configured deployment ID is authoritative, including one named exactly like a variant;
        // the catalog model behind it still supplies the effort.
        let configured = try azureProvider(models: [
            .init(id: "prod-sol", displayName: "Prod Sol", baseModelID: "gpt-6.2-sol-xhigh"),
            .init(id: "gpt-6.1-sol-high", baseModelID: "gpt-6.1-sol-high"),
            .init(id: "gpt-6.2-astra-max", baseModelID: "gpt-6.2-astra-max"),
            .init(id: "gpt-6-astra-max", baseModelID: "gpt-6-astra-max"),
            .init(id: "gpt-6-luna-low", baseModelID: "gpt-6-luna-low")
        ])
        try assertRoute(configured.requestRoute(for: .azureCustom(name: "prod-sol")), deploymentID: "prod-sol", row: XCTUnwrap(rowsByRaw["gpt-6.2-sol-xhigh"]))
        for raw in ["gpt-6.1-sol-high", "gpt-6.2-astra-max", "gpt-6-astra-max", "gpt-6-luna-low"] {
            let row = try XCTUnwrap(rowsByRaw[raw])
            try assertRoute(configured.requestRoute(for: .azureCustom(name: raw)), deploymentID: raw, row: row)
        }
        let olderVariant = try azureProvider(models: [.init(id: "gpt-5.4-high", baseModelID: "gpt-5.4-high")])
        try assertRoute(
            olderVariant.requestRoute(for: .azureCustom(name: "gpt-5.4-high")),
            deploymentID: "gpt-5.4-high",
            row: OpenAIRow(model: .gpt54High, raw: "gpt-5.4-high", wireModel: "gpt-5.4", effort: "high", displayName: "GPT-5.4 High")
        )

        // A variant without its own deployment uses the configured base-model deployment.
        let configuredBase = try azureProvider(models: [.init(id: "gpt-6.1-sol", baseModelID: "gpt-6.1-sol")])
        try assertRoute(
            configuredBase.requestRoute(for: .azureCustom(name: "gpt-6.1-sol-xhigh")),
            deploymentID: "gpt-6.1-sol",
            row: XCTUnwrap(rowsByRaw["gpt-6.1-sol-xhigh"])
        )
    }

    private func azureProvider(models: [AzureOpenAIConfiguration.ModelDescriptor]) throws -> AzureOpenAIProvider {
        try AzureOpenAIProvider(configuration: AzureOpenAIConfiguration(
            baseURL: XCTUnwrap(URL(string: "https://example.openai.azure.com")),
            apiKey: "test-key",
            apiVersion: "2025-04-01-preview",
            models: models
        ))
    }

    private func assertRoute(
        _ route: AzureOpenAIProvider.RequestRoute,
        deploymentID: String,
        row: OpenAIRow,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(route.deploymentID, deploymentID, row.raw, file: file, line: line)
        XCTAssertEqual(route.baseModel?.modelName, row.wireModel, row.raw, file: file, line: line)
        XCTAssertEqual(route.reasoningEffort, row.effort, row.raw, file: file, line: line)
        XCTAssertTrue(route.usesResponsesAPI, row.raw, file: file, line: line)
    }

    func testAnthropicAndOpenRouterRefreshRawsStayProviderSpecific() {
        let anthropicRows: [(AIModel, String, String)] = [
            (.claudeSonnet55, "claude-sonnet-5-5", "Claude Sonnet 5.5"),
            (.claudeSonnet5, "claude-sonnet-5", "Claude Sonnet 5"),
            (.claudeOpus55, "claude-opus-5-5", "Claude Opus 5.5"),
            (.claudeOpus5, "claude-opus-5", "Claude Opus 5"),
            (.claudeFable52, "claude-fable-5-2", "Claude Fable 5.2"),
            (.claudeFable51, "claude-fable-5-1", "Claude Fable 5.1"),
            (.claudeMythos51, "claude-mythos-5-1", "Claude Mythos 5.1 (Restricted)")
        ]
        let anthropicModels = Set(AIModel.modelsForProvider(.anthropic))
        for (model, raw, displayName) in anthropicRows {
            XCTAssertEqual(model.rawValue, raw)
            XCTAssertEqual(AIModel.fromModelName(raw), model, raw)
            XCTAssertTrue(anthropicModels.contains(model), raw)
            XCTAssertEqual(model.providerType, .anthropic, raw)
            XCTAssertEqual(model.modelName, raw)
            XCTAssertEqual(model.displayName, displayName)
        }

        // The Claude Code chat namespace stays distinct from direct Anthropic IDs with the same name.
        let claudeCodeSonnet55 = AIModel.fromModelName("claude_code__claude-sonnet-5-5")
        XCTAssertEqual(claudeCodeSonnet55, .claudeCodeModel(specifier: "claude-sonnet-5-5"))
        XCTAssertEqual(claudeCodeSonnet55?.providerType, .claudeCode)
        XCTAssertNotEqual(claudeCodeSonnet55, .claudeSonnet55)
        XCTAssertEqual(AIModel.fromModelName("claude-sonnet-5-5:high"), .claudeCodeModel(specifier: "claude-sonnet-5-5:high"))

        let openRouterRows: [(AIModel, String, String)] = [
            (.openrouterGpt62Sol, "openai/gpt-6.2-sol", "oRouter/GPT-6.2 Sol"),
            (.openrouterGpt62Astra, "openai/gpt-6.2-astra", "oRouter/GPT-6.2 Astra"),
            (.openrouterGpt61Sol, "openai/gpt-6.1-sol", "oRouter/GPT-6.1 Sol"),
            (.openrouterGpt6Astra, "openai/gpt-6-astra", "oRouter/GPT-6 Astra"),
            (.openrouterGpt6Luna, "openai/gpt-6-luna", "oRouter/GPT-6 Luna"),
            (.openrouterClaudeSonnet55, "anthropic/claude-sonnet-5.5", "oRouter/Claude Sonnet 5.5"),
            (.openrouterClaudeOpus55, "anthropic/claude-opus-5.5", "oRouter/Claude Opus 5.5"),
            (.openrouterClaudeFable52, "anthropic/claude-fable-5.2", "oRouter/Claude Fable 5.2"),
            (.openrouterClaudeFable51, "anthropic/claude-fable-5.1", "oRouter/Claude Fable 5.1")
        ]
        let openRouterModels = AIModel.modelsForProvider(.openRouter)
        for (model, raw, displayName) in openRouterRows {
            XCTAssertEqual(model.rawValue, raw)
            XCTAssertEqual(AIModel.fromModelName(raw), model, raw)
            XCTAssertTrue(openRouterModels.contains(model), raw)
            XCTAssertEqual(model.providerType, .openRouter, raw)
            XCTAssertTrue(model.isOpenRouterModel, raw)
            XCTAssertEqual(model.modelName, raw, "OpenRouter slugs keep their dotted versions on the wire")
            XCTAssertEqual(model.displayName, displayName)
        }
        // Anthropic's hyphenated IDs are not OpenRouter slugs, and restricted Mythos has no preset.
        XCTAssertNil(AIModel.fromModelName("anthropic/claude-sonnet-5-5"))
        XCTAssertFalse(openRouterModels.contains { $0.rawValue.contains("mythos") })
    }

    // MARK: - Catalog identity

    /// Every payload-free `AIModel` case, in declaration order. `AIModel` cannot be `CaseIterable`,
    /// so `isPayloadFree(_:)` keeps this list honest: a new case does not compile until it is
    /// classified there, and a new payload-free case belongs here too.
    private let staticModels: [AIModel] = [
        .gpt41, .gpt5, .gpt5Low, .gpt5High, .gpt5XHigh,
        .gpt54, .gpt54Low, .gpt54High, .gpt54XHigh, .gpt54Mini, .gpt54MiniLow, .gpt54MiniHigh, .gpt54MiniXHigh, .gpt54Nano,
        .gpt63Astra, .gpt63AstraLow, .gpt63AstraHigh, .gpt63AstraXHigh, .gpt63AstraMax,
        .gpt62Sol, .gpt62SolLow, .gpt62SolHigh, .gpt62SolXHigh, .gpt62SolMax,
        .gpt62Astra, .gpt62AstraLow, .gpt62AstraHigh, .gpt62AstraXHigh, .gpt62AstraMax,
        .gpt61Sol, .gpt61SolLow, .gpt61SolHigh, .gpt61SolXHigh, .gpt61SolMax,
        .gpt6Astra, .gpt6AstraLow, .gpt6AstraHigh, .gpt6AstraXHigh, .gpt6AstraMax,
        .gpt6Luna, .gpt6LunaLow, .gpt6LunaHigh, .gpt6LunaXHigh, .gpt6Sol,
        .gpt5CodexLow, .gpt5CodexMed, .gpt5CodexHigh, .gpt5CodexXHigh,
        .codexCliGpt56SolLow, .codexCliGpt56SolMedium, .codexCliGpt56SolHigh, .codexCliGpt56SolXHigh, .codexCliGpt56SolMax, .codexCliGpt56SolUltra,
        .codexCliGpt56TerraLow, .codexCliGpt56TerraMedium, .codexCliGpt56TerraHigh, .codexCliGpt56TerraXHigh, .codexCliGpt56TerraMax, .codexCliGpt56TerraUltra,
        .codexCliGpt56LunaLow, .codexCliGpt56LunaMedium, .codexCliGpt56LunaHigh, .codexCliGpt56LunaXHigh, .codexCliGpt56LunaMax,
        .codexCliGpt5Low, .codexCliGpt5Medium, .codexCliGpt5High, .codexCliGpt5XHigh,
        .codexCliGpt54Low, .codexCliGpt54Medium, .codexCliGpt54High, .codexCliGpt54XHigh, .codexCliGpt5Mini,
        .codexCliGpt5CodexLow, .codexCliGpt5CodexMedium, .codexCliGpt5CodexHigh, .codexCliGpt5CodexXHigh, .codexCliGpt5CodexMini,
        .gpt4o, .o3, .o1Preview, .o1Mini, .gpt5Pro, .gpt5ProXHigh, .gpt54Pro, .gpt54ProXHigh, .o3Low, .o3High,
        .claudeSonnet55, .claudeSonnet5, .claudeOpus55, .claudeOpus5, .claudeFable52, .claudeFable51, .claudeMythos51,
        .claude45Haiku, .claude4Sonnet, .claude4SonnetThinking, .claude4SonnetThinkingMax, .claude4Opus, .claude4OpusThinking,
        .geminiFlashLatest, .gemini2flashlite, .geminiProLatest, .geminiFlash2, .geminiFlash25, .geminiFlash25LitePreview,
        .geminiFlashThinking, .geminiPro25, .gemini3p1ProPreview, .gemini3FlashPreview,
        .deepseekChat, .deepseekReasoner, .ollama,
        .openrouterDeepseekChat, .openrouterGpt5, .openrouterGeminiFlash, .openrouterGeminiPro, .openrouterClaude4Sonnet, .openrouterClaude4Opus,
        .openrouterGpt62Sol, .openrouterGpt62Astra,
        .openrouterGpt61Sol, .openrouterGpt6Astra, .openrouterGpt6Luna, .openrouterClaudeSonnet55, .openrouterClaudeOpus55, .openrouterClaudeFable52, .openrouterClaudeFable51,
        .openrouterGeminiPro25,
        .fireworksDeepseekV3p1Terminus, .fireworksGLM46, .fireworksKimiK2Instruct0905, .fireworksGptOss120b,
        .fireworksQwen3235bA22bThinking2507, .fireworksQwen3Coder480bA35bInstruct, .fireworksQwen3235bA22bInstruct2507,
        .grok40709, .grokCodeFast1, .grok4FastReasoning, .grok4FastNonReasoning, .groqKimi,
        .zaiGLM52, .zaiGLM5, .zaiGLM5_0, .zaiGLM5Turbo, .zaiGLM47, .zaiGLM47Flash, .zaiGLM46, .zaiGLM45, .zaiGLM45Air, .zaiGLM45Flash,
        .claudeCode, .claudeCodeSonnet, .claudeCodeHaiku, .claudeCodeOpus
    ]

    /// Exhaustive over `AIModel` without a `default`.
    private func isPayloadFree(_ model: AIModel) -> Bool {
        switch model {
        case .openAIServiceTierVariant, .openrouterCustom, .openaiCustom, .openaiCustomResponses, .openaiCustomReasoning,
             .anthropicCustom, .geminiCustom, .deepseekCustom, .fireworksCustom, .azureCustom, .grokCustom, .groqCustom,
             .zaiCustom, .codexCustom, .openCodeCustom, .cursorCustom, .grokBuildCustom, .antigravityCustom,
             .customProvider, .customProviderUser, .claudeCodeModel:
            false
        case .gpt41, .gpt5, .gpt5Low, .gpt5High, .gpt5XHigh,
             .gpt54, .gpt54Low, .gpt54High, .gpt54XHigh, .gpt54Mini, .gpt54MiniLow, .gpt54MiniHigh, .gpt54MiniXHigh, .gpt54Nano,
             .gpt63Astra, .gpt63AstraLow, .gpt63AstraHigh, .gpt63AstraXHigh, .gpt63AstraMax,
             .gpt62Sol, .gpt62SolLow, .gpt62SolHigh, .gpt62SolXHigh, .gpt62SolMax,
             .gpt62Astra, .gpt62AstraLow, .gpt62AstraHigh, .gpt62AstraXHigh, .gpt62AstraMax,
             .gpt61Sol, .gpt61SolLow, .gpt61SolHigh, .gpt61SolXHigh, .gpt61SolMax,
             .gpt6Astra, .gpt6AstraLow, .gpt6AstraHigh, .gpt6AstraXHigh, .gpt6AstraMax,
             .gpt6Luna, .gpt6LunaLow, .gpt6LunaHigh, .gpt6LunaXHigh, .gpt6Sol,
             .gpt5CodexLow, .gpt5CodexMed, .gpt5CodexHigh, .gpt5CodexXHigh,
             .codexCliGpt56SolLow, .codexCliGpt56SolMedium, .codexCliGpt56SolHigh, .codexCliGpt56SolXHigh, .codexCliGpt56SolMax, .codexCliGpt56SolUltra,
             .codexCliGpt56TerraLow, .codexCliGpt56TerraMedium, .codexCliGpt56TerraHigh, .codexCliGpt56TerraXHigh, .codexCliGpt56TerraMax, .codexCliGpt56TerraUltra,
             .codexCliGpt56LunaLow, .codexCliGpt56LunaMedium, .codexCliGpt56LunaHigh, .codexCliGpt56LunaXHigh, .codexCliGpt56LunaMax,
             .codexCliGpt5Low, .codexCliGpt5Medium, .codexCliGpt5High, .codexCliGpt5XHigh,
             .codexCliGpt54Low, .codexCliGpt54Medium, .codexCliGpt54High, .codexCliGpt54XHigh, .codexCliGpt5Mini,
             .codexCliGpt5CodexLow, .codexCliGpt5CodexMedium, .codexCliGpt5CodexHigh, .codexCliGpt5CodexXHigh, .codexCliGpt5CodexMini,
             .gpt4o, .o3, .o1Preview, .o1Mini, .gpt5Pro, .gpt5ProXHigh, .gpt54Pro, .gpt54ProXHigh, .o3Low, .o3High,
             .claudeSonnet55, .claudeSonnet5, .claudeOpus55, .claudeOpus5, .claudeFable52, .claudeFable51, .claudeMythos51,
             .claude45Haiku, .claude4Sonnet, .claude4SonnetThinking, .claude4SonnetThinkingMax, .claude4Opus, .claude4OpusThinking,
             .geminiFlashLatest, .gemini2flashlite, .geminiProLatest, .geminiFlash2, .geminiFlash25, .geminiFlash25LitePreview,
             .geminiFlashThinking, .geminiPro25, .gemini3p1ProPreview, .gemini3FlashPreview,
             .deepseekChat, .deepseekReasoner, .ollama,
             .openrouterDeepseekChat, .openrouterGpt5, .openrouterGeminiFlash, .openrouterGeminiPro, .openrouterClaude4Sonnet, .openrouterClaude4Opus,
             .openrouterGpt62Sol, .openrouterGpt62Astra,
             .openrouterGpt61Sol, .openrouterGpt6Astra, .openrouterGpt6Luna, .openrouterClaudeSonnet55, .openrouterClaudeOpus55, .openrouterClaudeFable52, .openrouterClaudeFable51,
             .openrouterGeminiPro25,
             .fireworksDeepseekV3p1Terminus, .fireworksGLM46, .fireworksKimiK2Instruct0905, .fireworksGptOss120b,
             .fireworksQwen3235bA22bThinking2507, .fireworksQwen3Coder480bA35bInstruct, .fireworksQwen3235bA22bInstruct2507,
             .grok40709, .grokCodeFast1, .grok4FastReasoning, .grok4FastNonReasoning, .groqKimi,
             .zaiGLM52, .zaiGLM5, .zaiGLM5_0, .zaiGLM5Turbo, .zaiGLM47, .zaiGLM47Flash, .zaiGLM46, .zaiGLM45, .zaiGLM45Air, .zaiGLM45Flash,
             .claudeCode, .claudeCodeSonnet, .claudeCodeHaiku, .claudeCodeOpus:
            true
        }
    }

    func testEveryStaticModelHasDistinctCatalogIdentityAndRawValue() {
        XCTAssertEqual(staticModels.filter { !isPayloadFree($0) }.map { "\($0)" }, [])

        // Equality and hashing compare catalog identities, so a case mapped to another case's
        // identity is indistinguishable from it in comparisons, sets, and dictionary keys.
        var sharedIdentities: [String] = []
        for (index, model) in staticModels.enumerated() {
            for other in staticModels[(index + 1)...] where other == model {
                sharedIdentities.append("\(model) == \(other)")
            }
        }
        XCTAssertEqual(sharedIdentities, [])
        XCTAssertEqual(Set(staticModels).count, staticModels.count)

        // Only hidden legacy cases may lack a catalog entry and share the fallback raw value.
        let legacyUncataloged = Set([
            "gpt41", "gpt4o", "o3", "o3Low", "o3High", "o1Preview", "o1Mini",
            "geminiFlashLatest", "geminiProLatest", "geminiFlashThinking", "openrouterGeminiPro"
        ])
        let uncataloged = staticModels.filter { $0.rawValue == "unknown_model" }.map { "\($0)" }
        XCTAssertEqual(uncataloged.filter { !legacyUncataloged.contains($0) }, [])
        let catalogedRawValues = staticModels.map(\.rawValue).filter { $0 != "unknown_model" }
        let repeatedRawValues = Dictionary(grouping: catalogedRawValues, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted()
        XCTAssertEqual(repeatedRawValues, [])
    }

    // MARK: - Priority hints

    /// Each diff list's Codex hints, in order, ahead of its GPT-5.6 CLI entries: GPT-6.2 Sol, then GPT-6.1 Sol.
    private let solDiffHints: [(name: String, priorities: [AIModel], gpt62: [String], gpt61: [String])] = [
        (
            "simple", AIModel.simpleDiffPriority,
            ["gpt-6.2-sol-medium", "gpt-6.2-sol-low", "gpt-6.2-sol-high"],
            ["gpt-6.1-sol-medium", "gpt-6.1-sol-low", "gpt-6.1-sol-high"]
        ),
        (
            "medium", AIModel.mediumDiffPriority,
            ["gpt-6.2-sol-high", "gpt-6.2-sol-medium", "gpt-6.2-sol-low"],
            ["gpt-6.1-sol-high", "gpt-6.1-sol-medium", "gpt-6.1-sol-low"]
        ),
        (
            "high", AIModel.highDiffPriority,
            ["gpt-6.2-sol-high", "gpt-6.2-sol-xhigh", "gpt-6.2-sol-medium"],
            ["gpt-6.1-sol-high", "gpt-6.1-sol-xhigh", "gpt-6.1-sol-medium"]
        )
    ]

    func testDynamicCodexPriorityHintsDoNotCreateAvailableModels() {
        let discoveryState = CodexDiscoveryTestState.capture()
        defer { discoveryState.restore() }

        for list in solDiffHints {
            let codexEntries = list.priorities.filter { $0.providerType == .codex }
            XCTAssertEqual(
                Array(codexEntries.prefix(6)),
                (list.gpt62 + list.gpt61).map { AIModel.codexCustom(name: $0) },
                "\(list.name) hints are the exact discovered option identities, newest generation first"
            )
        }

        // Before discovery the picker holds the static GPT-5.6 entries only; selection must not
        // return a hinted GPT-6.2 or GPT-6.1 identity the catalog never offered.
        CodexDiscoveryTestState.setDiscoveredModels([])
        let staticCodex = AIModel.modelsForProvider(.codex)
        XCTAssertFalse(
            staticCodex.contains { $0.rawValue.contains("gpt-6.2") || $0.rawValue.contains("gpt-6.1") },
            "\(staticCodex.map(\.rawValue))"
        )
        let staticExpectations: [AIModel] = [.codexCliGpt56SolMedium, .codexCliGpt56SolHigh, .codexCliGpt56SolHigh]
        for (list, expected) in zip(solDiffHints, staticExpectations) {
            XCTAssertEqual(
                AIModel.findBestAvailableModel(in: staticCodex, desiredFormat: .diff, priorities: list.priorities),
                expected,
                list.name
            )
        }

        // A catalog advertising only one generation's Low satisfies only the hint naming that exact
        // option; the High list skips to the backfilled GPT-5.6 entry instead of inventing High.
        for family in ["gpt-6.2-sol", "gpt-6.1-sol"] {
            CodexDiscoveryTestState.setDiscoveredModels([
                CodexDiscoveryTestState.remoteModel(family, efforts: ["low"], isDefault: true)
            ])
            let partialCodex = AIModel.modelsForProvider(.codex)
            XCTAssertEqual(
                Set(partialCodex.compactMap { model -> String? in
                    guard case let .codexCustom(name) = model, name.hasPrefix("gpt-6."), !name.contains("-fast") else { return nil }
                    return name
                }),
                ["\(family)-low"],
                family
            )
            let partialExpectations: [AIModel] = [
                .codexCustom(name: "\(family)-low"),
                .codexCustom(name: "\(family)-low"),
                .codexCliGpt56SolHigh
            ]
            for (list, expected) in zip(solDiffHints, partialExpectations) {
                let picked = AIModel.findBestAvailableModel(in: partialCodex, desiredFormat: .diff, priorities: list.priorities)
                XCTAssertEqual(picked, expected, "\(family) \(list.name)")
                XCTAssertTrue(picked.map { partialCodex.contains($0) } == true, "\(family) \(list.name)")
            }
        }
    }

    func testPrioritySelectionPreservesRequestedEffort() {
        let discoveryState = CodexDiscoveryTestState.capture()
        defer { discoveryState.restore() }

        // Discovered Sol (with its synthesized Fast variants and every advertised effort) satisfies
        // each list's first hint at exactly that effort and standard service tier. With both
        // generations advertised the newer one wins, and without High it still outranks GPT-6.1 High.
        let codexStates: [(label: String, models: [CodexAppServerClient.RemoteModel], family: String)] = [
            ("GPT-6.1 only", CodexDiscoveryTestState.gpt61Models(), "gpt-6.1-sol"),
            ("both generations", CodexDiscoveryTestState.gpt62Models(), "gpt-6.2-sol")
        ]
        for state in codexStates {
            CodexDiscoveryTestState.setDiscoveredModels(state.models)
            let codex = AIModel.modelsForProvider(.codex)
            let withoutHigh = codex.filter { $0 != .codexCustom(name: "\(state.family)-high") }
            let codexExpectations: [(full: String, withoutHigh: String)] = [
                ("\(state.family)-medium", "\(state.family)-medium"),
                ("\(state.family)-high", "\(state.family)-medium"),
                ("\(state.family)-high", "\(state.family)-xhigh")
            ]
            for (list, expected) in zip(solDiffHints, codexExpectations) {
                for (available, name) in [(codex, expected.full), (withoutHigh, expected.withoutHigh)] {
                    let picked = AIModel.findBestAvailableModel(in: available, desiredFormat: .diff, priorities: list.priorities)
                    XCTAssertEqual(picked, .codexCustom(name: name), "\(state.label) \(list.name)")
                    XCTAssertEqual(
                        picked?.defaultReasoningEffort,
                        CodexModelSpecifier(raw: name).reasoningEffort?.rawValue,
                        "\(state.label) \(list.name)"
                    )
                    XCTAssertNil(picked?.codexServiceTier, "\(state.label) \(list.name)")
                }
            }
        }

        // Direct OpenAI entries keep the effort their position names in each list, and fall back to
        // the GPT-6.1 entry when no GPT-6.2 entry is offered, as for an Azure resource without one.
        let openAI = AIModel.modelsForProvider(.openAI)
        let withoutGPT62 = openAI.filter { !$0.rawValue.contains("gpt-6.2") }
        let directExpectations: [
            (priorities: [AIModel], format: PromptViewModel.FileEditFormat, model: AIModel, effort: String, fallback: AIModel)
        ] = [
            (AIModel.simpleDiffPriority, .diff, .gpt62SolLow, "low", .gpt61SolLow),
            (AIModel.mediumDiffPriority, .diff, .gpt62Sol, "medium", .gpt61Sol),
            (AIModel.highDiffPriority, .diff, .gpt62SolHigh, "high", .gpt61SolHigh),
            (AIModel.simpleWholePriority, .whole, .gpt6LunaLow, "low", .gpt6LunaLow),
            (AIModel.mediumWholePriority, .whole, .gpt62Sol, "medium", .gpt61Sol),
            (AIModel.highWholePriority, .whole, .gpt62SolHigh, "high", .gpt61SolHigh)
        ]
        for expected in directExpectations {
            let picked = AIModel.findBestAvailableModel(in: openAI, desiredFormat: expected.format, priorities: expected.priorities)
            XCTAssertEqual(picked, expected.model, expected.model.rawValue)
            XCTAssertEqual(picked?.defaultReasoningEffort, expected.effort, expected.model.rawValue)
            XCTAssertEqual(
                AIModel.findBestAvailableModel(in: withoutGPT62, desiredFormat: expected.format, priorities: expected.priorities),
                expected.fallback,
                expected.model.rawValue
            )
        }

        // Sonnet 5.5 precedes Sonnet 4 for direct Anthropic and OpenRouter keys.
        for list in solDiffHints {
            let anthropic = AIModel.modelsForProvider(.anthropic)
            XCTAssertEqual(AIModel.findBestAvailableModel(in: anthropic, desiredFormat: .diff, priorities: list.priorities), .claudeSonnet55, list.name)
            let openRouter: [AIModel] = [.openrouterClaude4Sonnet, .openrouterClaudeSonnet55]
            XCTAssertEqual(
                AIModel.findBestAvailableModel(in: openRouter, desiredFormat: .diff, priorities: list.priorities),
                .openrouterClaudeSonnet55,
                list.name
            )
        }
    }

    func testAntigravityRequiresExplicitSelection() {
        let antigravity = AIModel.antigravityCustom(name: "gemini-4-neon-high")
        for format in [PromptViewModel.FileEditFormat.diff, .whole] {
            XCTAssertNil(AIModel.findBestAvailableModel(in: [antigravity], desiredFormat: format, priorities: [antigravity]))
            XCTAssertEqual(
                AIModel.findBestAvailableModel(in: [antigravity, .claudeSonnet55], desiredFormat: format, priorities: [antigravity]),
                .claudeSonnet55
            )
        }
        XCTAssertNil(AIModel.firstAutomaticallyEligibleModel(in: [antigravity]))
        XCTAssertEqual(AIModel.fromModelName(antigravity.rawValue), antigravity)
    }

    func testRestrictedMythosIsNeverAnAutomaticFallback() {
        let restricted: [AIModel] = [
            .claudeMythos51,
            .anthropicCustom(name: "claude-mythos-5-1"),
            .anthropicCustom(name: " Claude-Mythos-5-1-thinking "),
            .anthropicCustom(name: "claude-mythos-5-1-thinking-max"),
            .claudeCodeModel(specifier: "claude-mythos-5-1"),
            .claudeCodeModel(specifier: "claude-mythos-5-1:max")
        ]
        for model in restricted {
            XCTAssertFalse(model.isEligibleForAutomaticSelection, model.rawValue)
        }
        let ordinary: [AIModel] = [
            .claudeSonnet55,
            .claudeFable52,
            .claudeFable51,
            .claudeCodeModel(specifier: "claude-sonnet-5-5:high"),
            .anthropicCustom(name: "claude-sonnet-5-5-thinking"),
            .openrouterClaudeFable52,
            .openrouterClaudeFable51,
            .gpt61SolHigh,
            .codexCustom(name: "gpt-6.1-sol-high")
        ]
        for model in ordinary {
            XCTAssertTrue(model.isEligibleForAutomaticSelection, model.rawValue)
        }

        // findBestAvailableModel: neither the priority step nor the unlisted fallback picks Mythos.
        for format in [PromptViewModel.FileEditFormat.diff, .whole] {
            XCTAssertNil(AIModel.findBestAvailableModel(in: restricted, desiredFormat: format, priorities: [.claudeMythos51]))
            XCTAssertEqual(
                AIModel.findBestAvailableModel(in: [.claudeMythos51, .claudeSonnet55], desiredFormat: format, priorities: [.claudeMythos51, .claudeSonnet55]),
                .claudeSonnet55
            )
            XCTAssertEqual(
                AIModel.findBestAvailableModel(in: restricted + [.claudeOpus55], desiredFormat: format, priorities: []),
                .claudeOpus55
            )
        }

        // Shared first-eligible helper used by the chat last-resort fallback and the provider-key
        // removal reset: with an Anthropic key saved, Mythos can lead the available list.
        let available: [AIModel] = [.claudeMythos51, .claudeOpus55, .gpt61Sol]
        XCTAssertEqual(AIModel.firstAutomaticallyEligibleModel(in: available), .claudeOpus55)
        XCTAssertEqual(AIModel.firstAutomaticallyEligibleModel(in: available, where: { !$0.isOpenAIModel }), .claudeOpus55)
        XCTAssertEqual(AIModel.firstAutomaticallyEligibleModel(in: available, where: { !$0.isAnthropicModel }), .gpt61Sol)
        XCTAssertNil(AIModel.firstAutomaticallyEligibleModel(in: restricted))
        XCTAssertNil(AIModel.firstAutomaticallyEligibleModel(in: [.claudeMythos51, .gpt61Sol], where: { !$0.isOpenAIModel }))

        // Explicit selections and saved pins are not filtered.
        XCTAssertEqual(AIModel.fromModelName("claude-mythos-5-1"), .claudeMythos51)
        XCTAssertEqual(
            ClaudeCodeAIModelCatalog.validatedModel(specifier: "claude-mythos-5-1:high"),
            .claudeCodeModel(specifier: "claude-mythos-5-1:high")
        )
    }
}
