// © 2026 High Gain Design. All rights reserved.

import Foundation
import Observation

/// Only the effective settings for the active provider participate in a check.
public struct AIProviderConfig: Equatable, Sendable {
    public let providerName: String
    public let model: String
    public let baseURL: String

    public init(providerName: String, model: String, customBaseURL: String) {
        self.providerName = providerName
        self.model = model
        self.baseURL = providerName == "custom"
            ? (try? OpenAIProvider.apiRoot(customBaseURL).absoluteString) ?? customBaseURL : ""
    }

    public static func fromUserDefaults(_ defaults: UserDefaults = .standard) -> Self {
        let name = defaults.string(forKey: "aiProvider") ?? "anthropic"
        let model = name == "custom" ? defaults.string(forKey: "aiCustomModel") ?? ""
            : defaults.string(forKey: "aiModel") ?? "claude-sonnet-4-6"
        return Self(providerName: name, model: model,
                    customBaseURL: defaults.string(forKey: "aiCustomBaseURL") ?? "http://localhost:11434/v1")
    }

    /// Legacy custom keys had no destination. The user can explicitly assign one in Settings.
    public var keyAccount: String? {
        switch providerName {
        case "custom": return (try? OpenAIProvider.apiRoot(baseURL)).map { "custom:" + $0.absoluteString }
        case "anthropic", "openai", "openrouter": return providerName
        default: return nil
        }
    }

    public func savedKey() -> String {
        keyAccount.flatMap { KeychainHelper.read(service: KeychainHelper.aiService, account: $0) } ?? ""
    }

    public func makeProvider() -> (any LLMProvider)? {
        let key = savedKey()
        guard providerName == "custom" || !key.isEmpty else { return nil }
        return makeLLMProvider(name: providerName, apiKey: key, baseURL: baseURL)
    }

    fileprivate func probe() async throws -> SummaryConnection.Status {
        let key = try keyAccount.flatMap {
            try KeychainHelper.read(service: KeychainHelper.aiService, account: $0, allowInteraction: false)
        } ?? ""
        if providerName != "custom" && key.isEmpty {
            return .needsKey
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 6
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let provider: any LLMProvider
        switch providerName {
        case "custom":
            let custom = OpenAIProvider(apiKey: key, baseURL: baseURL, name: "Custom", session: session)
            return .connected(models: try await custom.listModels().sorted())
        case "anthropic": provider = AnthropicProvider(apiKey: key, session: session)
        case "openai": provider = OpenAIProvider(apiKey: key, session: session)
        case "openrouter": provider = OpenRouterProvider(apiKey: key, session: session)
        default: throw LLMError.apiError("Unknown summary provider.")
        }
        try await provider.verifyKey()
        return .connected(models: [])
    }
}

/// This app-lifetime state is local to the current process. No results or keys enter synced defaults.
@MainActor @Observable
public final class SummaryConnection {
    public enum Status: Equatable, Sendable {
        case idle
        case checking
        case needsKey
        case connected(models: [String])
        case failed(String)
    }

    public private(set) var status: Status = .idle
    public private(set) var configuration: AIProviderConfig?
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private let probe: @Sendable (AIProviderConfig) async throws -> Status

    public init() {
        self.probe = { try await $0.probe() }
    }

    init(probe: @escaping @Sendable (AIProviderConfig) async throws -> Status) {
        self.probe = probe
    }

    /// Local and iCloud preference writes share this path. Key saves and manual retries force a new attempt.
    public func check(_ config: AIProviderConfig = .fromUserDefaults(), force: Bool = false) {
        guard force || config != configuration else { return }
        task?.cancel()
        configuration = config
        status = .checking
        task = Task { [probe] in
            do {
                if !force { try await Task.sleep(for: .milliseconds(450)) }
                let result = try await probe(config)
                guard !Task.isCancelled else { return }
                status = result
            } catch {
                guard !Task.isCancelled else { return }
                status = .failed(error.localizedDescription)
            }
        }
    }
}
