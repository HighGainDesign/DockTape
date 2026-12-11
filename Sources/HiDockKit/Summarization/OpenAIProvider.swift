// © 2026 High Gain Design. All rights reserved.

import Foundation

public struct OpenAIProvider: LLMProvider, Sendable {
    public let name: String
    public let defaultModel = "gpt-4o"
    public let availableModels = ["gpt-4o", "gpt-4o-mini", "gpt-4.1", "gpt-4.1-mini"]
    private let apiKey: String
    private let session: URLSession
    private let baseURL: String

    public init(
        apiKey: String,
        baseURL: String = "https://api.openai.com",
        name: String = "OpenAI",
        session: URLSession = .shared
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.name = name
        self.session = session
    }

    /// The normalized API root is also the scope of a custom server's Keychain entry.
    public static func apiRoot(_ baseURL: String) throws -> URL {
        let text = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            throw LLMError.apiError("Enter an HTTP or HTTPS base URL with a host and no credentials, query, or fragment.")
        }
        parts.scheme = scheme
        parts.host = host.lowercased()
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        if !parts.percentEncodedPath.hasSuffix("/v1") { parts.percentEncodedPath += "/v1" }
        guard let url = parts.url else { throw LLMError.apiError("Invalid base URL.") }
        return url
    }

    public func summarize(transcript: String, systemPrompt: String, model: String) async throws -> String {
        let url = try Self.apiRoot(baseURL).appending(path: "chat/completions")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300  // 5 minutes — local models on long transcripts can be slow
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let body: [String: Any] = [
            "model": model, "max_tokens": 4096,
            "messages": [["role": "system", "content": systemPrompt], ["role": "user", "content": transcript]]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? "No response body"
            throw LLMError.apiError("HTTP \(http.statusCode): \(body.prefix(200))")
        }
        return try Self.extractText(from: data)
    }

    public func verifyKey() async throws {
        _ = try await listModels()
    }

    /// Fetch available model IDs without sending a prompt or transcript.
    public func listModels() async throws -> [String] {
        let url = try Self.apiRoot(baseURL).appending(path: "models")
        var request = URLRequest(url: url)
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        return try await LLMConnectionProbe.models(request, session: session, key: apiKey)
    }

    public static func extractText(from data: Data) throws -> String {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
            throw LLMError.apiError(message)
        }
        guard let choices = json["choices"] as? [[String: Any]],
              let first = choices.first, let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw LLMError.invalidResponse
        }
        return content
    }
}
