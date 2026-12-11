// © 2026 High Gain Design. All rights reserved.

import Foundation
import HiDockKit

/// This Mac's explicit audio destination. Summary settings and shared-library metadata
/// never select a speech provider.
struct SpeechSettings: Codable, Equatable {
    enum Diarization: String, Codable {
        case local, native, off
    }

    var provider: HostedSpeechProvider?
    var baseURL = ""
    var model = ""
    var diarization: Diarization = .local
    // Older saved configurations omit this field and request timestamps.
    var customTextOnly: Bool?

    var requestsTextOnly: Bool {
        provider == .custom && diarization != .native && customTextOnly == true
    }

    static let defaultsKey = "speechProcessingConfiguration"
    static let keychainService = "design.highgain.docktape.speech"

    static func load(from defaults: UserDefaults = .standard) throws -> Self {
        guard let saved = defaults.object(forKey: defaultsKey) else { return Self() }
        guard let data = saved as? Data, let settings = try? JSONDecoder().decode(Self.self, from: data) else {
            throw ConfigurationError.unreadable
        }
        return settings
    }

    func save(to defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }

    var endpoint: URL? {
        guard let provider else { return nil }
        return try? HostedSpeechEngine.endpoint(provider: provider, baseURL: baseURL)
    }

    /// Include the scheme, port and path so moving to another endpoint requires its own key.
    var credentialAccount: String? {
        guard let provider, let endpoint else { return nil }
        return provider.rawValue + "|" + endpoint.absoluteString
    }

    func readKey() -> String {
        guard let credentialAccount else { return "" }
        return KeychainHelper.read(service: Self.keychainService, account: credentialAccount) ?? ""
    }

    func hostedEngine(apiKey: String) throws -> HostedSpeechEngine? {
        guard let provider else { return nil }
        if diarization == .native && !provider.supportsNativeDiarization(model: model) {
            throw ConfigurationError.unsupportedSpeakers
        }
        return try HostedSpeechEngine(provider: provider, model: model, apiKey: apiKey,
                                      baseURL: baseURL, diarize: diarization == .native, customTextOnly: requestsTextOnly)
    }

    enum ConfigurationError: LocalizedError {
        case unreadable, unsupportedSpeakers, destinationChanged, keyDeletionFailed

        var errorDescription: String? {
            switch self {
            case .unreadable: return "Open Speech settings and save your audio processing choice again."
            case .unsupportedSpeakers: return "Choose local speaker labels or turn them off for this model."
            case .destinationChanged: return "Speech settings changed. Start transcription again to use the new settings."
            case .keyDeletionFailed: return "The saved speech API key could not be removed from Keychain."
            }
        }
    }
}
