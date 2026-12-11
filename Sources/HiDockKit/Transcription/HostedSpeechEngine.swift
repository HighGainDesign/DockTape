// © 2026 High Gain Design. All rights reserved.

import Darwin
import Foundation

public enum HostedSpeechProvider: String, CaseIterable, Codable, Sendable {
    case custom, openAI, openRouter, deepgram

    public var maxAudioBytes: Int {
        self == .custom || self == .deepgram ? 1_000_000_000 : 25_000_000
    }

    public var defaultModel: String {
        switch self {
        case .custom: return "whisper-1"
        case .openAI: return "gpt-4o-transcribe-diarize"
        case .openRouter: return "openai/whisper-1"
        case .deepgram: return "nova-3"
        }
    }

    public func supportsNativeDiarization(model: String) -> Bool {
        let name = model.lowercased()
        switch self {
        case .custom: return true // The server operator chooses a compatible model.
        case .openAI: return name.hasPrefix("gpt-4o-transcribe-diarize")
        case .openRouter:
            return name.hasPrefix("deepgram/nova-") || name == "microsoft/mai-transcribe-2"
        case .deepgram: return !name.hasPrefix("whisper") && !name.hasPrefix("flux")
        }
    }
}

enum HostedSpeechError: LocalizedError {
    case invalidEndpoint, missingModel, invalidKey, invalidLanguage, unsupportedAudio, unreadableAudio
    case tooLarge(Int), stagingFailed, largeResponse, invalidResponse, emptyTranscript, http(Int), network

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "Enter an HTTPS speech API base URL, or an HTTP URL for a local server. Remove credentials, query parameters, and fragments."
        case .missingModel: return "Enter a speech model identifier."
        case .invalidKey: return "Check the API key in Speech settings."
        case .invalidLanguage: return "Enter a valid language code."
        case .unsupportedAudio: return "The speech service does not support this audio file type."
        case .unreadableAudio: return "The recording is empty or could not be read."
        case .tooLarge(let limit): return "This speech provider accepts recordings up to \(limit / 1_000_000) MB in DockTape. Use on-device transcription or select a smaller recording."
        case .stagingFailed: return "DockTape could not prepare the recording for upload. Check the available disk space."
        case .largeResponse: return "The speech service returned a transcript larger than DockTape can read."
        case .invalidResponse: return "The speech service returned an unreadable transcription response."
        case .emptyTranscript: return "The speech service returned no transcribed speech."
        case .http(401), .http(403): return "The speech service refused access. Check the speech API key and model permissions."
        case .http(400), .http(422): return "The speech service rejected the recording or request. Check the model, file format, and speaker settings."
        case .http(404): return "The speech endpoint or model was not found. Check Speech settings."
        case .http(413): return "The recording exceeds the speech server’s upload limit."
        case .http(429): return "The speech service rate or quota limit was reached. Check your account before retrying."
        case .http(let status): return "The speech service returned HTTP \(status)."
        case .network: return "Could not reach the speech service. Check the server address and network connection."
        }
    }
}

/// Sends one recording to the explicitly selected transcription endpoint.
public struct HostedSpeechEngine: TranscriptionEngine {
    private let provider: HostedSpeechProvider
    private let model: String
    private let apiKey: String
    private let endpointURL: URL
    private let customTextOnly: Bool
    private var diarize: Bool

    public var modelIdentifier: String { "\(provider.rawValue)/\(model)" }
    public var isReady: Bool { true }

    public init(provider: HostedSpeechProvider, model: String, apiKey: String,
                baseURL: String = "", diarize: Bool = true, customTextOnly: Bool = false) throws {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, model.utf8.count <= 512,
              model.rangeOfCharacter(from: .controlCharacters) == nil else { throw HostedSpeechError.missingModel }
        guard (provider == .custom || !key.isEmpty),
              key.rangeOfCharacter(from: .controlCharacters) == nil else { throw HostedSpeechError.invalidKey }

        self.endpointURL = try Self.endpoint(provider: provider, baseURL: baseURL)
        self.provider = provider
        self.model = model
        self.apiKey = key
        self.customTextOnly = provider == .custom && customTextOnly
        self.diarize = diarize && !self.customTextOnly
    }

    public func withDiarizationDisabled() -> HostedSpeechEngine {
        var engine = self
        engine.diarize = false
        return engine
    }

    public static func endpoint(provider: HostedSpeechProvider, baseURL: String) throws -> URL {
        switch provider {
        case .openAI: return URL(string: "https://api.openai.com/v1/audio/transcriptions")!
        case .openRouter: return URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!
        case .deepgram: return URL(string: "https://api.deepgram.com/v1/listen")!
        case .custom: break
        }

        let raw = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.contains("\\"), let url = URL(string: raw, encodingInvalidCharacters: false),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              components.scheme?.lowercased() == "https" || (components.scheme?.lowercased() == "http" && isLocalHost(host))
        else { throw HostedSpeechError.invalidEndpoint }

        let path = url.pathComponents
        if path.suffix(2) == ["audio", "transcriptions"] { return url }
        let base = url.path.isEmpty || url.path == "/" ? url.appendingPathComponent("v1") : url
        return base.appendingPathComponent("audio/transcriptions")
    }

    private static func isLocalHost(_ host: String) -> Bool {
        let address = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 {
            return withUnsafeBytes(of: ipv4) { bytes in
                bytes[0] == 127 || bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                    || (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254)
            }
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, address, &ipv6) == 1 {
            return withUnsafeBytes(of: ipv6) { bytes in
                (bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1)
                    || bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
            }
        }
        // Exclude legacy integer/hex IPv4 spellings which URL loaders can resolve as public IPs.
        let label = host.utf8
        return host.hasSuffix(".local") || (!host.contains(".") && label.first.map { (97...122).contains($0) } == true
            && label.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
    }

    public func transcribe(audioURL: URL, language: String?, onProgress: (@Sendable (Double) -> Void)?) async throws -> [Transcript.Segment] {
        try await transcribe(audioURL: audioURL, language: language, onProgress: onProgress) { request in
            try await Self.send(request, configuration: .ephemeral)
        }
    }

    /// Inject the request transport in tests so synthetic recordings never leave the process.
    func transcribe(audioURL: URL, language: String?, onProgress: (@Sendable (Double) -> Void)? = nil,
                    send: (URLRequest) async throws -> Data) async throws -> [Transcript.Segment] {
        try Task.checkCancellation()
        var stagingURL: URL?
        defer { if let stagingURL { try? FileManager.default.removeItem(at: stagingURL) } }
        let request = try makeRequest(audioURL: audioURL, language: language, stagingURL: &stagingURL)
        try Task.checkCancellation()
        onProgress?(0.1)
        let response = try await send(request)
        try Task.checkCancellation()
        let result = try HostedSpeechResponse.segments(from: response, provider: provider, diarize: diarize)
        try Task.checkCancellation()
        onProgress?(1)
        return result
    }

    static func send(_ request: URLRequest, configuration config: URLSessionConfiguration) async throws -> Data {
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 900
        let session = URLSession(configuration: config, delegate: SpeechRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw HostedSpeechError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else { throw HostedSpeechError.http(http.statusCode) }
            let limit = 16 * 1024 * 1024
            guard response.expectedContentLength <= limit else { throw HostedSpeechError.largeResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw HostedSpeechError.largeResponse }
                data.append(byte)
            }
            return data
        } catch let error as HostedSpeechError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw HostedSpeechError.network
        }
    }

    private func makeRequest(audioURL: URL, language: String?, stagingURL: inout URL?) throws -> URLRequest {
        let format = audioURL.pathExtension.lowercased()
        let mimeTypes = ["mp3": "audio/mpeg", "mp4": "audio/mp4", "m4a": "audio/mp4", "wav": "audio/wav",
                         "flac": "audio/flac", "ogg": "audio/ogg", "webm": "audio/webm", "aac": "audio/aac",
                         "mpeg": "audio/mpeg", "mpga": "audio/mpeg"]
        guard let mime = mimeTypes[format] else { throw HostedSpeechError.unsupportedAudio }
        if let language, language.isEmpty || language.utf8.count > 64 || !language.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        }) { throw HostedSpeechError.invalidLanguage }
        guard audioURL.isFileURL, let info = try? audioURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size > 0 else { throw HostedSpeechError.unreadableAudio }
        guard size <= provider.maxAudioBytes else { throw HostedSpeechError.tooLarge(provider.maxAudioBytes) }
        var header = Data()
        var trailer = Data()
        var request = URLRequest(url: endpointURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            let prefix = provider == .deepgram ? "Token" : "Bearer"
            request.setValue("\(prefix) \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let native = diarize && provider.supportsNativeDiarization(model: model)
        switch provider {
        case .deepgram:
            var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)!
            var items = [URLQueryItem(name: "model", value: model), URLQueryItem(name: "utterances", value: "true"),
                         URLQueryItem(name: "smart_format", value: "true")]
            if native { items.append(URLQueryItem(name: "diarize_model", value: "latest")) }
            if let language { items.append(URLQueryItem(name: "language", value: language)) }
            else { items.append(URLQueryItem(name: "detect_language", value: "true")) }
            components.queryItems = items
            request.url = components.url
            request.setValue(mime, forHTTPHeaderField: "Content-Type")
        case .openRouter:
            var audio = Data()
            audio.reserveCapacity(size)
            try Self.copyAudio(audioURL, size: size) { audio.append($0) }
            let timestamped = native || model.lowercased().contains("whisper") || model.hasPrefix("deepgram/")
                || model == "microsoft/mai-transcribe-2"
            var json: [String: Any] = ["model": model, "input_audio": ["format": format, "data": audio.base64EncodedString()],
                                       "response_format": timestamped ? "verbose_json" : "json"]
            if native { json["diarize"] = true }
            else if timestamped { json["timestamp_granularities"] = ["segment"] }
            json["language"] = language
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json, options: .withoutEscapingSlashes)
            return request
        case .openAI, .custom:
            let boundary = UUID().uuidString
            func part(_ name: String, _ value: String) {
                header.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
            }
            part("model", model)
            if let language { part("language", language) }
            if native {
                part("response_format", "diarized_json")
                part("chunking_strategy", "auto")
            } else if customTextOnly || model.lowercased().hasPrefix("gpt-4o") {
                part("response_format", "json")
                if model.lowercased().hasPrefix("gpt-4o-transcribe-diarize") { part("chunking_strategy", "auto") }
            } else {
                part("response_format", "verbose_json")
                part("timestamp_granularities[]", "segment")
            }
            header.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.\(format)\"\r\nContent-Type: \(mime)\r\n\r\n".utf8)
            trailer = Data("\r\n--\(boundary)--\r\n".utf8)
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        }
        if size > 25_000_000 {
            // Materialize a stable, private body for URLSession. Only a copy chunk is held in memory.
            var template = Array(FileManager.default.temporaryDirectory.appendingPathComponent("docktape-speech-XXXXXX").path.utf8CString)
            let fd = mkstemp(&template)
            guard fd >= 0 else { throw HostedSpeechError.stagingFailed }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            let url = URL(fileURLWithPath: String(cString: template))
            stagingURL = url
            do {
                try file.write(contentsOf: header)
                try Self.copyAudio(audioURL, size: size) { try file.write(contentsOf: $0) }
                try file.write(contentsOf: trailer)
            } catch let error as HostedSpeechError { throw error }
            catch is CancellationError { throw CancellationError() }
            catch { throw HostedSpeechError.stagingFailed }
            guard let stream = InputStream(url: url) else { throw HostedSpeechError.stagingFailed }
            request.httpBodyStream = stream
            request.setValue(String(header.count + size + trailer.count), forHTTPHeaderField: "Content-Length")
        } else {
            header.reserveCapacity(header.count + size + trailer.count)
            try Self.copyAudio(audioURL, size: size) { header.append($0) }
            header.append(trailer)
            request.httpBody = header
        }
        return request
    }

    private static func copyAudio(_ url: URL, size: Int, consume: (Data) throws -> Void) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw HostedSpeechError.unreadableAudio }
        defer { try? handle.close() }
        var total = 0
        while true {
            try Task.checkCancellation()
            let chunk: Data?
            do { chunk = try handle.read(upToCount: min(1 << 20, size + 1 - total)) }
            catch { throw HostedSpeechError.unreadableAudio }
            guard let chunk, !chunk.isEmpty else { break }
            total += chunk.count
            guard total <= size else { throw HostedSpeechError.unreadableAudio }
            try consume(chunk)
        }
        guard total == size else { throw HostedSpeechError.unreadableAudio }
    }
}

/// A redirect must never replay a recording or credentials to a different destination.
private final class SpeechRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
