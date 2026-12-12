// Licensed under GPL-3.0. See LICENSE.
//
//  AIConfigService.swift
//  Nook
//
//  Manages AI configuration persistence via JSON file
//

import CryptoKit
import Darwin
import Foundation
import NookSettings
import NookWeb
import OSLog

@MainActor
@Observable
class AIConfigService {
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Nook", category: "AIConfig")

    private(set) var config: AIConfiguration
    private let configURL: URL

    // Convenience accessors
    var providers: [AIProviderConfig] { config.providers }
    var models: [AIModelConfig] { config.models }
    var generationConfig: AIGenerationConfig {
        get { config.generationConfig }
        set {
            config.generationConfig = newValue
            save()
        }
    }
    var mcpServers: [MCPServerConfig] {
        get { config.mcpServers }
        set {
            config.mcpServers = newValue
            save()
        }
    }
    var browserToolsConfig: BrowserToolsConfig {
        get { config.browserToolsConfig }
        set {
            config.browserToolsConfig = newValue
            save()
        }
    }

    var activeProvider: AIProviderConfig? {
        config.providers.first { $0.id == config.activeProviderId }
    }

    var activeModel: AIModelConfig? {
        config.models.first { $0.id == config.activeModelId }
    }

    var activeProviderType: AIProviderType? {
        activeProvider?.providerType
    }

    // Dynamic model lists (fetched from APIs)
    var openRouterModels: [AIModelConfig] = []
    var ollamaModels: [AIModelConfig] = []
    var openAIModels: [AIModelConfig] = []
    var anthropicModels: [AIModelConfig] = []
    var isFetchingModels: Bool = false

    init(configURL: URL, keychainService: String) {
        AIKeychainStorage.shared.useService(keychainService)
        self.configURL = configURL

        // Load or create default config
        if let loaded = AIConfigService.load(from: configURL) {
            self.config = loaded
        } else {
            self.config = AIConfigService.createDefaultConfig()
        }

        if config.addMissingProviders([.openAI, .anthropic]) {
            save()
        }
        addOnDeviceProvider()
        replaceUneditedSystemPrompt()
    }

    // MARK: - Persistence

    func save() {
        do {
            let dir = configURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(config)
            // Create the staging file with owner-only permissions (0600) before writing any bytes,
            // then atomically rename into place so there is never a world-readable window on disk.
            let tempURL = dir.appendingPathComponent(".ai_config.\(UUID().uuidString).tmp")
            let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
            }
            var wroteAll = false
            defer {
                close(fd)
                if !wroteAll { _ = unlink(tempURL.path) }
            }
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = write(fd, base.advanced(by: written), raw.count - written)
                    if n <= 0 {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    written += n
                }
            }
            if rename(tempURL.path, configURL.path) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            wroteAll = true
        } catch {
            Self.log.error("Failed to save AI config: \(error.localizedDescription)")
        }
    }

    private static func load(from url: URL) -> AIConfiguration? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AIConfiguration.self, from: data)
    }

    // MARK: - Provider Management

    func setActiveProvider(_ providerId: String) {
        config.activeProviderId = providerId
        // Auto-select first model for this provider
        if let firstModel = config.models.first(where: { $0.providerId == providerId }) {
            config.activeModelId = firstModel.id
        }
        save()
    }

    func setActiveModel(_ modelId: String) {
        config.activeModelId = modelId
        save()
    }

    func updateProvider(_ provider: AIProviderConfig, apiKey: String? = nil) {
        // Save API key to Keychain if provided
        if let apiKey = apiKey {
            AIKeychainStorage.shared.saveAPIKey(apiKey, for: provider.id)
        }

        if let index = config.providers.firstIndex(where: { $0.id == provider.id }) {
            config.providers[index] = provider
        } else {
            config.providers.append(provider)
        }
        save()
    }

    func removeProvider(_ providerId: String) {
        config.providers.removeAll { $0.id == providerId }
        config.models.removeAll { $0.providerId == providerId }
        if config.activeProviderId == providerId {
            config.activeProviderId = config.providers.first?.id
            config.activeModelId = nil
        }
        // Delete API key from Keychain
        AIKeychainStorage.shared.deleteAPIKey(for: providerId)
        save()
    }

    /// Update only the API key for a provider (stored in Keychain)
    func updateProviderAPIKey(_ providerId: String, apiKey: String) {
        AIKeychainStorage.shared.saveAPIKey(apiKey, for: providerId)
    }

    func addCustomProvider(name: String, baseURL: String, apiKey: String = "") {
        let provider = AIProviderConfig(
            displayName: name,
            providerType: .openAICompatible,
            apiKey: apiKey,
            baseURL: baseURL
        )
        config.providers.append(provider)
        save()
    }

    // MARK: - Model Management

    func addModel(_ model: AIModelConfig) {
        if !config.models.contains(where: { $0.id == model.id && $0.providerId == model.providerId }) {
            config.models.append(model)
            save()
        }
    }

    func addModelById(_ modelId: String, displayName: String?, providerId: String) {
        addModel(Self.customModel(modelId, displayName: displayName, providerId: providerId))
    }

    /// A model added by its id rather than from a provider's list.
    static func customModel(_ modelId: String, displayName: String? = nil, providerId: String) -> AIModelConfig {
        AIModelConfig(
            id: modelId,
            displayName: displayName ?? modelId,
            providerId: providerId,
            isCustom: true,
            capabilities: AIModelCapabilities(toolCalling: true, streaming: true, webSearch: true)
        )
    }

    func removeModel(_ modelId: String, providerId: String) {
        config.models.removeAll { $0.id == modelId && $0.providerId == providerId }
        if config.activeModelId == modelId {
            config.activeModelId = config.models.first(where: { $0.providerId == providerId })?.id
        }
        save()
    }

    func modelsForProvider(_ providerId: String) -> [AIModelConfig] {
        config.models.filter { $0.providerId == providerId }
    }

    func modelsForActiveProvider() -> [AIModelConfig] {
        guard let providerId = config.activeProviderId else { return [] }
        return modelsForProvider(providerId)
    }

    // MARK: - Page Translation

    /// Thinking counts against the same cap as the reply. A 4,000-character batch's JSON reply takes
    /// at most about 5,000 tokens, which leaves the rest for thinking; a reply cut off at the cap is
    /// not valid JSON, so only that batch goes on device.
    private static let translationMaxTokens = 16_384

    private static func hasKey(_ provider: AIProviderConfig) -> Bool { !provider.apiKey.isEmpty }

    var translationEngine: PageTranslationEngine { config.translationEngine ?? .onDevice }

    var translationProviders: [AIProviderConfig] { config.translationProviders(hasKey: Self.hasKey) }

    var translationProvider: AIProviderConfig? {
        translationProviders.first { $0.id == config.translationProviderId }
    }

    var translationModel: AIModelConfig? {
        config.translationTarget(hasKey: Self.hasKey)?.model
    }

    /// Choosing the AI engine with nothing usable chosen yet picks the first provider and its first model.
    func setTranslationEngine(_ engine: PageTranslationEngine) {
        config.translationEngine = engine
        if engine == .ai, translationModel == nil {
            let provider = translationProvider ?? translationProviders.first
            config.translationProviderId = provider?.id
            config.translationModelId = provider.flatMap { config.translationModels(for: $0.id).first?.id }
        }
        save()
    }

    func setTranslationProvider(_ providerId: String) {
        config.translationProviderId = providerId
        config.translationModelId = config.translationModels(for: providerId).first?.id
        save()
    }

    func setTranslationModel(_ modelId: String) {
        config.translationModelId = modelId
        save()
    }

    func addTranslationModel(_ model: AIModelConfig) {
        config.addTranslationModel(model)
        save()
    }

    /// What pages translate with: on device, or the chosen model, which gets the instructions and
    /// one request and returns the reply's text.
    var pageTranslation: PageTranslationSetting {
        guard translationEngine == .ai else { return .onDevice }
        guard let target = config.translationTarget(hasKey: Self.hasKey),
              let client = AIService.hostedProvider(for: target.provider)
        else { return .ai(nil) }
        let modelId = target.model.id
        let model = AITranslationModel(providerId: target.provider.id, modelId: modelId) { instructions, request in
            do {
                return try await client.sendMessage(
                    messages: [AIMessage(role: .system, content: instructions), AIMessage(role: .user, content: request)],
                    model: modelId,
                    config: AIGenerationConfig(temperature: 0, maxTokens: Self.translationMaxTokens, systemPrompt: instructions, streamingEnabled: false),
                    tools: [],
                    onStream: { _ in }
                ).content
            } catch let error as AIProviderError where error.failsEveryRequest {
                throw AITranslationModelUnavailable(reason: error.localizedDescription)
            }
        }
        return .ai(model)
    }

    // MARK: - MCP Server Management

    func addMCPServer(_ server: MCPServerConfig) {
        config.mcpServers.append(server)
        save()
    }

    func updateMCPServer(_ server: MCPServerConfig) {
        if let index = config.mcpServers.firstIndex(where: { $0.id == server.id }) {
            config.mcpServers[index] = server
            save()
        }
    }

    func removeMCPServer(_ serverId: String) {
        config.mcpServers.removeAll { $0.id == serverId }
        save()
    }

    // MARK: - Fetch Dynamic Models

    func fetchOpenRouterModels(search: String? = nil) async {
        isFetchingModels = true
        defer { isFetchingModels = false }

        guard let provider = config.providers.first(where: { $0.providerType == .openRouter }),
              !provider.apiKey.isEmpty else { return }

        do {
            var urlString = "https://openrouter.ai/api/v1/models"
            if let search = search, !search.isEmpty {
                urlString += "?search=\(search.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? search)"
            }
            guard let url = URL(string: urlString) else { return }

            var request = URLRequest(url: url)
            request.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 15.0

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else { return }

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let modelsArray = json?["data"] as? [[String: Any]] else { return }

            var fetched: [AIModelConfig] = []
            for modelDict in modelsArray {
                guard let modelId = modelDict["id"] as? String,
                      let name = modelDict["name"] as? String else { continue }

                let contextLength = modelDict["context_length"] as? Int ?? 128_000
                let topProvider = modelDict["top_provider"] as? [String: Any]
                let maxOutput = topProvider?["max_completion_tokens"] as? Int ?? 4096

                let model = AIModelConfig(
                    id: modelId,
                    displayName: name,
                    providerId: provider.id,
                    capabilities: AIModelCapabilities(
                        toolCalling: true,
                        streaming: true,
                        webSearch: true,
                        contextWindow: contextLength,
                        maxOutput: maxOutput
                    )
                )
                fetched.append(model)
            }

            openRouterModels = fetched
        } catch {
            Self.log.error("Failed to fetch OpenRouter models: \(error.localizedDescription)")
        }
    }

    func fetchOllamaModels() async {
        isFetchingModels = true
        defer { isFetchingModels = false }

        guard let provider = config.providers.first(where: { $0.providerType == .ollama }) else { return }

        do {
            guard let url = URL(string: "\(provider.baseURL)/api/tags") else {
                ollamaModels = []
                return
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 5.0

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                ollamaModels = []
                return
            }

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let modelsArray = json?["models"] as? [[String: Any]] else {
                ollamaModels = []
                return
            }

            var fetched: [AIModelConfig] = []
            for modelDict in modelsArray {
                guard let name = modelDict["name"] as? String else { continue }
                let model = AIModelConfig(
                    id: name,
                    displayName: name,
                    providerId: provider.id,
                    capabilities: AIModelCapabilities(
                        toolCalling: true,
                        streaming: true,
                        webSearch: false
                    )
                )
                fetched.append(model)
            }

            ollamaModels = fetched.sorted { $0.displayName < $1.displayName }
        } catch {
            Self.log.error("Failed to fetch Ollama models: \(error.localizedDescription)")
            ollamaModels = []
        }
    }

    func fetchOpenAIModels() async {
        guard let provider = config.providers.first(where: { $0.providerType == .openAI }),
              !provider.apiKey.isEmpty else { return }
        var request = URLRequest(url: URL(string: "\(provider.baseURL)/models")!)
        request.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "Authorization")
        openAIModels = await fetchModels(request) {
            try OpenAICompatibleProvider.models(from: $0, providerId: provider.id).filter { AIProviderType.openAI.isChatModel($0.id) }
        }
    }

    func fetchAnthropicModels() async {
        guard let provider = config.providers.first(where: { $0.providerType == .anthropic }),
              !provider.apiKey.isEmpty else { return }
        let request = AnthropicProvider.request("models?limit=1000", baseURL: provider.baseURL, apiKey: provider.apiKey)
        anthropicModels = await fetchModels(request) { try AnthropicProvider.models(from: $0, providerId: provider.id) }
    }

    private func fetchModels(_ request: URLRequest, parse: (Data) throws -> [AIModelConfig]) async -> [AIModelConfig] {
        isFetchingModels = true
        defer { isFetchingModels = false }

        var request = request
        request.timeoutInterval = 15.0
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else { return [] }
            return try parse(data)
        } catch {
            Self.log.error("Failed to fetch models: \(error.localizedDescription)")
            return []
        }
    }

    // MARK: - Default Configuration

    private static func createDefaultConfig() -> AIConfiguration {
        let geminiProvider = AIProviderConfig(
            id: "gemini",
            displayName: "Google Gemini",
            providerType: .gemini
        )
        let openRouterProvider = AIProviderConfig(
            id: "openrouter",
            displayName: "OpenRouter",
            providerType: .openRouter
        )
        let ollamaProvider = AIProviderConfig(
            id: "ollama",
            displayName: "Ollama (Local)",
            providerType: .ollama,
            baseURL: "http://localhost:11434"
        )

        return AIConfiguration(
            providers: [geminiProvider, openRouterProvider, ollamaProvider],
            models: [],
            activeProviderId: nil,
            activeModelId: nil,
            generationConfig: AIGenerationConfig(),
            mcpServers: [],
            browserToolsConfig: BrowserToolsConfig(executionMode: .askBeforeExecuting)
        )
    }

    // MARK: - On-Device Provider

    /// Lists Apple Intelligence first and makes it the active provider when nothing usable is chosen:
    /// no provider, no model, or a provider still missing its key. A working setup is left alone.
    private func addOnDeviceProvider() {
        let id = AppleIntelligenceProvider.providerId
        var changed = false
        if !config.providers.contains(where: { $0.id == id }) {
            config.providers.insert(AIProviderConfig(id: id, displayName: AIProviderType.appleIntelligence.displayName, providerType: .appleIntelligence), at: 0)
            changed = true
        }
        if !config.models.contains(where: { $0.id == AppleIntelligenceProvider.modelId }) {
            config.models.append(AIModelConfig(id: AppleIntelligenceProvider.modelId, displayName: "On-Device", providerId: id, capabilities: AIModelCapabilities(toolCalling: true)))
            changed = true
        }
        let usable = config.activeModelId != nil && activeProvider.map { !$0.providerType.requiresAPIKey || !$0.apiKey.isEmpty } == true
        if !usable, AppleIntelligenceProvider.isAvailable {
            config.activeProviderId = id
            config.activeModelId = AppleIntelligenceProvider.modelId
            changed = true
        }
        if changed { save() }
    }

    /// Exact UTF-8 hashes of the shipped defaults. Customized prompts stay as entered.
    private static let previousDefaultPromptHashes: Set<String> = [
        "711d0701b5580efd395aa9c85e233349b9d50e4ef3b60b937d6eef722ab978b9", // Before September 2026
        "f083779d0f615c6df6d3311ef8edd03e2f96bcd86c3f851497bfc84cb1c99737", // Before the Bark rebrand
    ]

    private func replaceUneditedSystemPrompt() {
        let hash = SHA256.hash(data: Data(config.generationConfig.systemPrompt.utf8)).map { String(format: "%02x", $0) }.joined()
        guard Self.previousDefaultPromptHashes.contains(hash) else { return }
        config.generationConfig.systemPrompt = AIGenerationConfig.defaultSystemPrompt
        save()
    }
}
