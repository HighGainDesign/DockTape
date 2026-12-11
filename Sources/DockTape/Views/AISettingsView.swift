// © 2026 High Gain Design. All rights reserved.

import SwiftUI
import HiDockKit

struct AISettingsView: View {
    let health: SummaryConnection

    @AppStorage("aiProvider") private var providerName = "anthropic"
    @AppStorage("aiModel") private var selectedModel = "claude-sonnet-4-6"
    @AppStorage("aiCustomBaseURL") private var customBaseURL = "http://localhost:11434/v1"
    @AppStorage("aiCustomModel") private var customModel = ""
    @AppStorage("autoSummarize") private var autoSummarize = false
    @AppStorage("autoSummarizeTemplate") private var autoSummarizeTemplate = "meeting"

    private var config: AIProviderConfig {
        .init(providerName: providerName, model: providerName == "custom" ? customModel : selectedModel,
              customBaseURL: customBaseURL)
    }

    var body: some View {
        Form {
            Section("Provider") {
                Picker("Provider", selection: Binding(get: { providerName }, set: { name in
                    providerName = name
                    if name != "custom", let provider = makeLLMProvider(name: name, apiKey: "") {
                        selectedModel = provider.defaultModel
                    }
                })) {
                    Text("Anthropic").tag("anthropic")
                    Text("OpenAI").tag("openai")
                    Text("OpenRouter").tag("openrouter")
                    Divider()
                    Text("Custom (OpenAI-compatible)").tag("custom")
                }

                if providerName == "custom" {
                    TextField("Base URL", text: $customBaseURL)
                        .textFieldStyle(.roundedBorder)
                        .help("e.g., http://localhost:11434/v1 for Ollama")
                    HStack {
                        TextField("Model name", text: $customModel)
                            .textFieldStyle(.roundedBorder)
                        if health.configuration == config, case let .connected(models) = health.status, !models.isEmpty {
                            Menu("Choose Model") {
                                ForEach(models, id: \.self) { model in
                                    Button(model) { customModel = model }
                                }
                            }
                            .fixedSize()
                        }
                    }
                } else {
                    Picker("Model", selection: $selectedModel) {
                        let provider = makeLLMProvider(name: providerName, apiKey: "")
                        ForEach(provider?.availableModels ?? [], id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                }
            }

            Section(providerName == "custom" ? "API Key (optional)" : "API Key") {
                SummaryKeyEditor(config: config, health: health)
                    .id(config.keyAccount)
            }

            Section("Connection on This Mac") {
                SummaryConnectionLabel(health: health, config: config)
                Button("Test Connection") { health.check(config, force: true) }
                    .help("Check the server using the saved key. No prompt or transcript is sent.")
            }

            Section("Automation") {
                Toggle("Auto-summarize after transcription", isOn: $autoSummarize)
                    .disabled(health.status == .needsKey)
                if autoSummarize {
                    Picker("Default template", selection: $autoSummarizeTemplate) {
                        ForEach(TemplateStore.builtInDefaults) { t in
                            Text(t.name).tag(t.id)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: config, initial: true) { _, config in health.check(config) }
    }
}

private struct SummaryKeyEditor: View {
    let config: AIProviderConfig
    let health: SummaryConnection

    @State private var apiKey = ""
    @State private var savedKey = ""
    @State private var hasLegacyKey = false
    @State private var errorMessage: String?

    var body: some View {
        SecureField("API Key", text: $apiKey)
            .textFieldStyle(.roundedBorder)
            .onSubmit { if apiKey != savedKey { save(apiKey) } }
            .onAppear {
                savedKey = config.savedKey()
                apiKey = savedKey
                hasLegacyKey = config.providerName == "custom" && config.keyAccount != nil && savedKey.isEmpty
                    && !(KeychainHelper.read(service: KeychainHelper.aiService, account: "custom") ?? "").isEmpty
            }
        Button("Save and Test Key") { save(apiKey) }
            .disabled(config.keyAccount == nil || apiKey == savedKey)
        if hasLegacyKey {
            Button("Use Previous Key for This Server") {
                if let legacy = KeychainHelper.read(service: KeychainHelper.aiService, account: "custom") {
                    save(legacy)
                }
            }
            Text("Your previous custom key was saved without a server address. Assign it to \(config.baseURL) to use it here.")
                .font(.caption)
        }
        if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
    }

    private func save(_ key: String) {
        guard let account = config.keyAccount, account == AIProviderConfig.fromUserDefaults().keyAccount else { return }
        do {
            try KeychainHelper.save(key: key, service: KeychainHelper.aiService, account: account)
            savedKey = key
            apiKey = key
            hasLegacyKey = false
            errorMessage = nil
            health.check(force: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct SummaryConnectionLabel: View {
    let health: SummaryConnection
    let config: AIProviderConfig

    var body: some View {
        Group {
            switch health.configuration == config ? health.status : .checking {
            case .idle, .checking:
                Label("Checking summary connection…", systemImage: "clock")
            case .needsKey:
                Label("Save an API key on this Mac to connect.", systemImage: "key")
            case .connected(let models):
                if config.providerName == "custom" && config.model.isEmpty {
                    Label("Model list reached. Enter or choose a model.", systemImage: "list.bullet")
                } else if config.providerName == "custom" && !models.contains(config.model) {
                    Label("Model list reached. The server did not list \(config.model).", systemImage: "exclamationmark.triangle")
                } else {
                    Label(config.providerName == "openrouter" ? "API key accepted." : "Model list reached.",
                          systemImage: "checkmark.circle")
                }
            case .failed(let message):
                let destination = (try? OpenAIProvider.apiRoot(config.baseURL))?.host()
                let title = destination.map { "Summary connection to \($0) failed." } ?? "Summary connection failed."
                Label("\(title) \(message)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }
}
