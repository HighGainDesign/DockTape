// © 2026 High Gain Design. All rights reserved.

import Foundation

public protocol LLMProvider: Sendable {
    var name: String { get }
    var defaultModel: String { get }
    var availableModels: [String] { get }
    func summarize(transcript: String, systemPrompt: String, model: String) async throws -> String
    func verifyKey() async throws
}

/// Build a provider by name.
public func makeLLMProvider(
    name: String,
    apiKey: String,
    baseURL: String = "http://localhost:11434/v1"
) -> (any LLMProvider)? {
    switch name {
    case "anthropic":  return AnthropicProvider(apiKey: apiKey)
    case "openai":     return OpenAIProvider(apiKey: apiKey)
    case "openrouter": return OpenRouterProvider(apiKey: apiKey)
    case "custom":     return OpenAIProvider(apiKey: apiKey, baseURL: baseURL, name: "Custom")
    default:           return nil
    }
}

public enum LLMError: LocalizedError {
    case apiError(String)
    case networkError(Error)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .apiError(let msg): return msg
        case .networkError(let err): return err.localizedDescription
        case .invalidResponse: return "Invalid response from API"
        }
    }
}

/// Read-only probes bypass caches and stop at redirects, including same-host redirects
/// that could lead outside a custom endpoint's credential scope.
enum LLMConnectionProbe {
    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func get(_ request: URLRequest, session: URLSession, key: String) async throws -> [String: Any] {
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 6
        request.httpShouldHandleCookies = false
        let (data, response) = try await session.data(for: request, delegate: RedirectDelegate())
        guard let http = response as? HTTPURLResponse else { throw LLMError.invalidResponse }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(http.statusCode) else {
            let plainText = http.mimeType == "text/plain" && data.count <= 2048
                ? String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let detail = (json?["error"] as? [String: Any])?["message"] as? String
                ?? json?["error"] as? String ?? json?["message"] as? String
                ?? plainText ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            let safeDetail = key.isEmpty ? detail : detail.replacingOccurrences(of: key, with: "[redacted]")
            throw LLMError.apiError("HTTP \(http.statusCode): \(safeDetail.prefix(240))")
        }
        guard let json else { throw LLMError.invalidResponse }
        return json
    }

    static func models(_ request: URLRequest, session: URLSession, key: String) async throws -> [String] {
        let json = try await get(request, session: session, key: key)
        guard let entries = json["data"] as? [[String: Any]] else { throw LLMError.invalidResponse }
        return try entries.map { entry in
            guard let id = entry["id"] as? String, !id.isEmpty else { throw LLMError.invalidResponse }
            return id
        }
    }
}
