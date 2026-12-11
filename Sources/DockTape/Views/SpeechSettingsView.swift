// © 2026 High Gain Design. All rights reserved.

import HiDockKit
import SwiftUI

struct SpeechSettingsView: View {
    let isTranscribing: Bool
    @State private var draft = SpeechSettings()
    @State private var key = ""
    @State private var message: String?

    var body: some View {
        Form {
            Section("Transcription") {
                Picker("Process audio with", selection: Binding(get: { draft.provider }, set: selectProvider)) {
                    Text("This Mac · Parakeet v3").tag(nil as HostedSpeechProvider?)
                    Text("Custom OpenAI-compatible server").tag(Optional(HostedSpeechProvider.custom))
                    Text("OpenAI").tag(Optional(HostedSpeechProvider.openAI))
                    Text("OpenRouter").tag(Optional(HostedSpeechProvider.openRouter))
                    Text("Deepgram").tag(Optional(HostedSpeechProvider.deepgram))
                }
                if let provider = draft.provider {
                    if provider == .custom {
                        TextField("Base URL", text: Binding(get: { draft.baseURL }, set: changeEndpoint),
                                  prompt: Text("https://server.example/v1"))
                    }
                    TextField("Speech model", text: Binding(get: { draft.model }, set: changeModel))
                    if provider == .custom && draft.diarization != .native {
                        Picker("Server response", selection: Binding(get: { draft.requestsTextOnly }, set: selectTextOnly)) {
                            Text("Timestamped segments").tag(false)
                            Text("JSON text only").tag(true)
                        }
                    }
                    SecureField(provider == .custom ? "Speech API key (optional)" : "Speech API key", text: $key)
                        .disabled(draft.credentialAccount == nil)
                }
            }

            Section("Speaker labels") {
                if draft.requestsTextOnly {
                    Text("Text-only responses have no timestamps or speaker labels.")
                } else {
                    Picker("Identify speakers", selection: $draft.diarization) {
                        if draft.provider?.supportsNativeDiarization(model: draft.model) == true {
                            Text("Speech provider").tag(SpeechSettings.Diarization.native)
                        }
                        Text("This Mac · Sortformer").tag(SpeechSettings.Diarization.local)
                        Text("Off").tag(SpeechSettings.Diarization.off)
                    }
                }
                if draft.provider != nil && draft.diarization == .local && !draft.requestsTextOnly {
                    Text("Sortformer matches speakers on this Mac when the server returns timed segments. Plain-text results have no speaker labels.")
                        .font(.caption)
                } else if draft.provider == .custom && draft.diarization == .native {
                    Text("The server and model must support diarized JSON responses.")
                        .font(.caption)
                }
            }

            Section {
                if draft.provider == nil {
                    Text("Recordings are transcribed on this Mac.")
                } else if let endpoint = draft.endpoint, let provider = draft.provider {
                    Text("After saving, transcribing a recording uploads its audio to \(endpoint.absoluteString). Summarizing a recording without a transcript also uploads its audio.")
                        .textSelection(.enabled)
                    Text("Maximum recording size: \(ByteCountFormatter.string(fromByteCount: Int64(provider.maxAudioBytes), countStyle: .decimal)).")
                        .font(.caption)
                    if endpoint.scheme?.lowercased() == "http" {
                        Text("HTTP sends audio and any API key without encryption.").font(.caption)
                    }
                } else {
                    Text("Enter the speech server’s base URL to see where recordings will be sent.")
                }
                Button(draft.provider == nil ? "Save Speech Settings" : "Save and Enable Audio Uploads") { save() }
                if let message { Text(message).font(.caption) }
                if isTranscribing { Text("Speech settings can be changed after the current queue finishes.").font(.caption) }
            }
        }
        .formStyle(.grouped)
        .disabled(isTranscribing)
        .onAppear {
            do { draft = try SpeechSettings.load(); key = draft.readKey() }
            catch { message = error.localizedDescription }
        }
        .onChange(of: draft) { _, _ in message = nil }
        .onChange(of: key) { _, _ in message = nil }
    }

    private func selectProvider(_ provider: HostedSpeechProvider?) {
        guard provider != draft.provider else { return }
        draft.provider = provider
        draft.customTextOnly = nil
        draft.model = provider?.defaultModel ?? ""
        draft.diarization = provider != .custom && provider?.supportsNativeDiarization(model: draft.model) == true ? .native : .local
        key = draft.readKey()
    }

    private func selectTextOnly(_ value: Bool) {
        draft.customTextOnly = value
        if value { draft.diarization = .off }
    }

    private func changeEndpoint(_ value: String) {
        let oldAccount = draft.credentialAccount
        draft.baseURL = value
        if oldAccount != draft.credentialAccount { key = draft.readKey() }
    }

    private func changeModel(_ value: String) {
        draft.model = value
        if draft.diarization == .native && draft.provider?.supportsNativeDiarization(model: value) != true {
            draft.diarization = .local
        }
    }

    private func save() {
        do {
            _ = try draft.hostedEngine(apiKey: key)
            if let account = draft.credentialAccount, key != draft.readKey() {
                if key.isEmpty {
                    guard KeychainHelper.delete(service: SpeechSettings.keychainService, account: account) else {
                        throw SpeechSettings.ConfigurationError.keyDeletionFailed
                    }
                } else {
                    try KeychainHelper.save(key: key, service: SpeechSettings.keychainService, account: account)
                }
            }
            try draft.save()
            message = "Speech settings saved on this Mac."
        } catch {
            message = error.localizedDescription
        }
    }
}
