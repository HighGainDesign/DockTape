// © 2026 High Gain Design. All rights reserved.

import XCTest
@testable import HiDockKit

final class LLMProviderTests: XCTestCase {

    func testAnthropicParseResponse() throws {
        let json = """
        {
            "content": [{"type": "text", "text": "Here is the summary."}],
            "model": "claude-sonnet-4-6",
            "role": "assistant"
        }
        """
        let data = Data(json.utf8)
        let text = try AnthropicProvider.extractText(from: data)
        XCTAssertEqual(text, "Here is the summary.")
    }

    func testAnthropicParseErrorResponse() {
        let json = """
        {"type": "error", "error": {"type": "authentication_error", "message": "invalid x-api-key"}}
        """
        let data = Data(json.utf8)
        XCTAssertThrowsError(try AnthropicProvider.extractText(from: data)) { error in
            XCTAssertTrue(error.localizedDescription.contains("invalid x-api-key"))
        }
    }

    func testOpenAIParseResponse() throws {
        let json = """
        {
            "choices": [{"message": {"role": "assistant", "content": "Summary text here."}}]
        }
        """
        let data = Data(json.utf8)
        let text = try OpenAIProvider.extractText(from: data)
        XCTAssertEqual(text, "Summary text here.")
    }

    func testOpenAIParseErrorResponse() {
        let json = """
        {"error": {"message": "Invalid API key", "type": "invalid_request_error"}}
        """
        let data = Data(json.utf8)
        XCTAssertThrowsError(try OpenAIProvider.extractText(from: data)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Invalid API key"))
        }
    }

    func testAnthropicProviderDefaults() {
        let provider = AnthropicProvider(apiKey: "test")
        XCTAssertEqual(provider.name, "Anthropic")
        XCTAssertFalse(provider.availableModels.isEmpty)
        XCTAssertTrue(provider.availableModels.contains(provider.defaultModel))
    }

    func testOpenAIProviderDefaults() {
        let provider = OpenAIProvider(apiKey: "test")
        XCTAssertEqual(provider.name, "OpenAI")
        XCTAssertFalse(provider.availableModels.isEmpty)
        XCTAssertTrue(provider.availableModels.contains(provider.defaultModel))
    }

    func testOpenRouterProviderDefaults() {
        let provider = OpenRouterProvider(apiKey: "test")
        XCTAssertEqual(provider.name, "OpenRouter")
        XCTAssertFalse(provider.availableModels.isEmpty)
        XCTAssertTrue(provider.availableModels.contains(provider.defaultModel))
    }
}

private final class ProbeURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertLessThanOrEqual(request.timeoutInterval, 6)
        var code = 200
        var contentType = "application/json"
        var body = #"{"data":[{"id":"demo"}]}"#
        switch (url.host, url.path) {
        case ("api.anthropic.com", "/v1/models"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test")
        case ("api.openai.com", "/v1/models"), ("server.example", "/prefix/v1/models"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        case ("openrouter.ai", "/api/v1/key"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
            body = #"{"data":{"label":"example"}}"#
        case ("forbidden.example", "/v1/models"):
            code = 403
            body = #"{"error":{"message":"Key secret123 lacks access"}}"#
        case ("retired.example", "/v1/models"):
            code = 410
            contentType = "text/plain"
            body = "This API has moved."
        case ("invalid.example", "/v1/models"):
            body = "<html>Login</html>"
        case ("nokey.example", "/v1/models"):
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        default:
            XCTFail("Unexpected connection check destination")
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": contentType])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension LLMProviderTests {
    private func probeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProbeURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testAllConnectionChecksUseShortReadOnlyRequests() async throws {
        let session = probeSession()
        defer { session.invalidateAndCancel() }
        try await AnthropicProvider(apiKey: "test", session: session).verifyKey()
        try await OpenRouterProvider(apiKey: "test", session: session).verifyKey()
        try await OpenAIProvider(apiKey: "test", session: session).verifyKey()
        let models = try await OpenAIProvider(apiKey: "test", baseURL: "https://server.example/prefix/v1/",
                                               session: session).listModels()
        XCTAssertEqual(models, ["demo"])
        try await OpenAIProvider(apiKey: "", baseURL: "http://nokey.example", session: session).verifyKey()
    }

    func testConnectionFailurePreservesHTTPReasonAndRedactsKey() async {
        let session = probeSession()
        defer { session.invalidateAndCancel() }
        do {
            try await OpenAIProvider(apiKey: "secret123", baseURL: "https://forbidden.example",
                                     session: session).verifyKey()
            XCTFail("Expected a forbidden response")
        } catch {
            XCTAssertEqual(error.localizedDescription, "HTTP 403: Key [redacted] lacks access")
        }
        do {
            try await OpenAIProvider(apiKey: "", baseURL: "https://retired.example", session: session).verifyKey()
            XCTFail("Expected the retired endpoint's explanation")
        } catch {
            XCTAssertEqual(error.localizedDescription, "HTTP 410: This API has moved.")
        }
        do {
            try await OpenAIProvider(apiKey: "", baseURL: "https://invalid.example", session: session).verifyKey()
            XCTFail("An HTML login page cannot verify a model API")
        } catch {
            XCTAssertEqual(error.localizedDescription, LLMError.invalidResponse.localizedDescription)
        }
    }

    func testCustomKeysFollowValidatedEndpoint() throws {
        func config(_ url: String) -> AIProviderConfig {
            .init(providerName: "custom", model: "demo", customBaseURL: url)
        }
        let original = config("https://server.example/a/v1/")
        XCTAssertEqual(original, config("https://SERVER.example/a"))
        XCTAssertNotNil(original.keyAccount)
        for other in ["http://server.example/a", "https://other.example/a", "https://server.example/b",
                      "https://server.example:8443/a"] {
            XCTAssertNotEqual(original.keyAccount, config(other).keyAccount)
        }
        for invalid in ["", "%", "/relative", "file:///tmp/path", "https://user:password@host",
                        "https://example.com?token=secret", "https://example.com#fragment", "http://["] {
            XCTAssertNil(config(invalid).keyAccount)
            XCTAssertThrowsError(try OpenAIProvider.apiRoot(invalid))
        }
        let cloud = AIProviderConfig(providerName: "openai", model: "demo", customBaseURL: "https://one.example")
        XCTAssertEqual(cloud, .init(providerName: "openai", model: "demo", customBaseURL: "https://two.example"))
        XCTAssertEqual(cloud.keyAccount, "openai")
    }

    func testInvalidCustomURLFailsGenerationBeforeNetwork() async {
        do {
            _ = try await OpenAIProvider(apiKey: "", baseURL: "http://[")
                .summarize(transcript: "", systemPrompt: "", model: "demo")
            XCTFail("Expected an invalid base URL")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("base URL"))
        }
    }

    @MainActor
    func testCancelledProbeCannotReplaceNewerResult() async {
        let firstStarted = expectation(description: "old probe started")
        let secondStarted = expectation(description: "new probe started")
        let (release, gate) = AsyncStream<Void>.makeStream()
        let first = AIProviderConfig(providerName: "custom", model: "first", customBaseURL: "http://one.example")
        let second = AIProviderConfig(providerName: "custom", model: "second", customBaseURL: "http://two.example")
        let health = SummaryConnection { config in
            if config == first {
                firstStarted.fulfill()
                // This transport intentionally ignores the calling task's cancellation.
                await Task.detached { for await _ in release { break } }.value
                throw LLMError.apiError("retired server")
            }
            secondStarted.fulfill()
            return .connected(models: ["second"])
        }
        health.check(first, force: true)
        let firstAttempt = health.task
        await fulfillment(of: [firstStarted], timeout: 2)
        health.check(second, force: true)
        XCTAssertEqual(health.status, .checking)
        await fulfillment(of: [secondStarted], timeout: 2)
        gate.yield()
        gate.finish()
        await firstAttempt?.value
        await health.task?.value
        XCTAssertEqual(health.status, .connected(models: ["second"]))
        XCTAssertEqual(health.configuration, second)
    }
}

extension LLMProviderTests {
    @MainActor
    func testAutomaticChecksCoalesceAndManualRetryRechecksSavedKey() async {
        let started = expectation(description: "latest configuration and forced retry")
        started.expectedFulfillmentCount = 2
        let old = AIProviderConfig(providerName: "custom", model: "one", customBaseURL: "https://old.example")
        let latest = AIProviderConfig(providerName: "custom", model: "two", customBaseURL: "https://new.example")
        let health = SummaryConnection { config in
            XCTAssertEqual(config, latest)
            started.fulfill()
            return .connected(models: ["two"])
        }
        health.check(old)
        health.check(latest)
        let first = health.task
        health.check(latest)
        XCTAssertEqual(health.task, first)
        await first?.value
        health.check(latest, force: true)
        XCTAssertNotEqual(health.task, first)
        await health.task?.value
        await fulfillment(of: [started], timeout: 2)
    }
}
