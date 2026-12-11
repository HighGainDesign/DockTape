// © 2026 High Gain Design. All rights reserved.

import XCTest
@testable import HiDockKit

final class HostedSpeechTests: XCTestCase {
    private let bytes = Data("synthetic test audio".utf8)
    private var audioURL: URL!

    override func setUpWithError() throws {
        audioURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp3")
        try bytes.write(to: audioURL)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: audioURL)
    }

    func testCustomEndpointAndCredentialScope() throws {
        for (base, path) in [("https://speech.example", "/v1/audio/transcriptions"),
                             ("https://speech.example/gateway/v1/", "/gateway/v1/audio/transcriptions"),
                             ("https://speech.example/v1/audio/transcriptions", "/v1/audio/transcriptions")] {
            XCTAssertEqual(try HostedSpeechEngine.endpoint(provider: .custom, baseURL: base).path, path)
        }
        for host in ["localhost", "127.0.0.1", "[::1]", "10.2.3.4", "172.31.0.1", "192.168.1.2",
                     "169.254.2.2", "[fd00::1]", "speechbox.local", "speechbox"] {
            XCTAssertNoThrow(try HostedSpeechEngine.endpoint(provider: .custom, baseURL: "http://\(host):8080/v1"), host)
        }
        for url in ["file:///x", "https:///v1", "https://user:pass@example.com", "https://server?token=x",
                    "https://server#frag", "http://example.com", "http://8.8.8.8", "http://134744072",
                    "http://0x08080808", "http://172.32.0.1", "http://[2001:4860:4860::8888]", "https://example.com:99999"] {
            XCTAssertThrowsError(try HostedSpeechEngine.endpoint(provider: .custom, baseURL: url), url)
        }
        XCTAssertEqual(try HostedSpeechEngine.endpoint(provider: .openAI, baseURL: "https://other.example").host, "api.openai.com")
        XCTAssertThrowsError(try HostedSpeechEngine(provider: .openAI, model: "whisper-1", apiKey: ""))
        XCTAssertThrowsError(try HostedSpeechEngine(provider: .custom, model: "a\r\nb", apiKey: "", baseURL: "https://speech.example"))
        XCTAssertThrowsError(try HostedSpeechEngine(provider: .openRouter, model: "model", apiKey: "a\nb"))
    }

    func testCustomWhisperUploadsMultipartAndReceivesTimestamps() async throws {
        let engine = try HostedSpeechEngine(provider: .custom, model: "whisper-large", apiKey: "",
                                            baseURL: "http://localhost:8080/service/v1/", diarize: false)
        let segments = try await engine.transcribe(audioURL: audioURL, language: "fr") { request in
            XCTAssertEqual(request.url?.absoluteString, "http://localhost:8080/service/v1/audio/transcriptions")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
            XCTAssertTrue(header.hasPrefix("multipart/form-data; boundary="))
            let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(body.contains("name=\"response_format\"\r\n\r\nverbose_json"))
            XCTAssertTrue(body.contains("name=\"timestamp_granularities[]\"\r\n\r\nsegment"))
            XCTAssertTrue(body.contains("name=\"language\"\r\n\r\nfr"))
            XCTAssertTrue(body.contains("filename=\"audio.mp3\""))
            XCTAssertFalse(body.contains(self.audioURL.lastPathComponent))
            XCTAssertTrue(body.contains(String(decoding: self.bytes, as: UTF8.self)))
            return Data(#"{"segments":[{"text":" Bonjour","start":1.25,"end":3,"speaker":"guest"}]}"#.utf8)
        }
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "Bonjour")
        XCTAssertEqual(segments.first?.startTime, 1.25)
        XCTAssertEqual(segments.first?.endTime, 3)
        XCTAssertNil(segments.first?.speakerID)
    }

    func testCustomTextOnlyAndWordOnlyLocalAlignment() async throws {
        let engine = try HostedSpeechEngine(provider: .custom, model: "my-stt", apiKey: "", baseURL: "https://example.com",
                                            diarize: false, customTextOnly: true)
        let untimed = try await engine.transcribe(audioURL: audioURL, language: nil) { request in
            let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(body.contains("name=\"response_format\"\r\n\r\njson"))
            XCTAssertFalse(body.contains("timestamp_granularities"))
            XCTAssertFalse(body.contains("chunking_strategy"))
            return Data(#"{"text":"Complete transcript."}"#.utf8)
        }
        XCTAssertEqual(untimed.map(\.text), ["Complete transcript."])
        XCTAssertEqual(untimed.first?.endTime, 0)
        let words = Data(#"{"words":[{"word":"Hi.","start":0,"end":0.2},{"word":"Hello.","start":0.3,"end":0.7}]}"#.utf8)
        let timed = try HostedSpeechResponse.segments(from: words, provider: .custom, diarize: false)
        XCTAssertEqual(timed.map(\.startTime), [0, 0.3])
        XCTAssertEqual(timed.map(\.text), ["Hi.", "Hello."])
    }

    func testOpenAIAndCustomNativeSpeakers() async throws {
        for provider in [HostedSpeechProvider.openAI, .custom] {
            let model = provider == .custom ? "my-diarizer" : provider.defaultModel
            let engine = try HostedSpeechEngine(provider: provider, model: model, apiKey: "dummy", baseURL: "https://speech.example")
            let segments = try await engine.transcribe(audioURL: audioURL, language: nil) { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer dummy")
                let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
                XCTAssertTrue(body.contains("name=\"response_format\"\r\n\r\ndiarized_json"))
                XCTAssertTrue(body.contains("name=\"chunking_strategy\"\r\n\r\nauto"))
                XCTAssertFalse(body.contains("timestamp_granularities"))
                return Data(#"{"segments":[{"start":0,"end":1,"text":"Yes.","speaker":"A"},{"start":1,"end":2,"text":"Hello.","speaker":"B"},{"start":2,"end":3,"text":"Hi.","speaker":"A"}]}"#.utf8)
            }
            XCTAssertEqual(segments.map(\.speakerID), ["Speaker 1", "Speaker 2", "Speaker 1"])
        }
    }

    func testOpenRouterWhisperJSONAndPlainTextOnlyModel() async throws {
        for (model, timestamped) in [("openai/whisper-1", true), ("openai/gpt-4o-transcribe", false)] {
            let engine = try HostedSpeechEngine(provider: .openRouter, model: model, apiKey: "dummy")
            let segments = try await engine.transcribe(audioURL: audioURL, language: "en") { request in
                XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer dummy")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
                XCTAssertEqual(json["input_audio"] as? [String: String], ["data": self.bytes.base64EncodedString(), "format": "mp3"])
                XCTAssertEqual(json["model"] as? String, model)
                XCTAssertEqual(json["language"] as? String, "en")
                XCTAssertEqual(json["response_format"] as? String, timestamped ? "verbose_json" : "json")
                XCTAssertEqual(json["timestamp_granularities"] as? [String], timestamped ? ["segment"] : nil)
                return Data(#"{"text":"Entire transcript.","duration":123}"#.utf8)
            }
            XCTAssertEqual(segments.map(\.text), ["Entire transcript."])
            XCTAssertEqual(segments.first?.startTime, 0)
            XCTAssertEqual(segments.first?.endTime, 0)
        }
    }

    func testOpenRouterUsesWordSpeakersWhenSegmentHasNone() async throws {
        let engine = try HostedSpeechEngine(provider: .openRouter, model: "deepgram/nova-3", apiKey: "dummy")
        let segments = try await engine.transcribe(audioURL: audioURL, language: nil) { request in
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(json["diarize"] as? Bool, true)
            return Data(#"{"segments":[{"text":"Hi. Fine, thanks.","start":0,"end":2}],"words":[{"start":0,"end":0.4,"speaker":0,"word":"Hi."},{"start":1,"end":1.4,"speaker":1,"word":"Fine,"},{"start":1.5,"end":2,"speaker":1,"word":"thanks."}]}"#.utf8)
        }
        XCTAssertEqual(segments.map(\.text), ["Hi.", "Fine, thanks."])
        XCTAssertEqual(segments.map(\.speakerID), ["Speaker 1", "Speaker 2"])
    }

    func testDeepgramRawAudioAndWipSuppressesSpeakerAssignments() async throws {
        let engine = try HostedSpeechEngine(provider: .deepgram, model: "nova-3", apiKey: "dummy")
        for enabled in [true, false] {
            let selected = enabled ? engine : engine.withDiarizationDisabled()
            let segments = try await selected.transcribe(audioURL: audioURL, language: nil) { request in
                XCTAssertEqual(request.url?.host, "api.deepgram.com")
                XCTAssertEqual(request.url?.path, "/v1/listen")
                XCTAssertEqual(request.httpBody, self.bytes)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "audio/mpeg")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Token dummy")
                let items = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(items?.first { $0.name == "diarize_model" }?.value, enabled ? "latest" : nil)
                XCTAssertEqual(items?.first { $0.name == "detect_language" }?.value, "true")
                return Data(#"{"results":{"utterances":[{"speaker":0,"transcript":"Hello","start":1,"end":2},{"speaker":1,"transcript":"Yes?","start":2.5,"end":5}]}}"#.utf8)
            }
            XCTAssertEqual(segments.map(\.speakerID), enabled ? ["Speaker 1", "Speaker 2"] : [nil, nil])
            XCTAssertEqual(segments.map(\.startTime), [1, 2.5])
        }
    }

    func testInvalidOrMissingTimingsPreserveCompleteTextWithoutFabricatingSpeakers() throws {
        for end in ["-1", "4294967296", "null", "0"] {
            let json = """
            {"text":"First. Second.","segments":[{"start":0,"end":1,"speaker":"A","text":"First."},
              {"start":1,"end":\(end),"speaker":"B","text":"Second."}]}
            """
            let segments = try HostedSpeechResponse.segments(from: Data(json.utf8), provider: .custom, diarize: true)
            XCTAssertEqual(segments.map(\.text), ["First. Second."])
            XCTAssertEqual(segments.first?.endTime, 0)
            XCTAssertNil(segments.first?.speakerID)
        }
        XCTAssertThrowsError(try HostedSpeechResponse.segments(from: Data(#"{"text":" "}"#.utf8), provider: .custom, diarize: false))
        XCTAssertThrowsError(try HostedSpeechResponse.segments(from: Data("private detail".utf8), provider: .openAI, diarize: false)) {
            XCTAssertFalse($0.localizedDescription.contains("private detail"))
        }
    }

    func testTooLargeRecordingIsRejectedBeforeUpload() async throws {
        let file = try FileHandle(forWritingTo: audioURL)
        try file.truncate(atOffset: 25_000_001)
        try file.close()
        let engine = try HostedSpeechEngine(provider: .openAI, model: "whisper-1", apiKey: "dummy")
        do {
            _ = try await engine.transcribe(audioURL: audioURL, language: nil) { _ in
                XCTFail("An oversized recording reached the transport")
                return Data()
            }
            XCTFail("Expected file limit")
        } catch HostedSpeechError.tooLarge {}
    }

    func testLargeSelfHostedRecordingStreamsCompleteMultipartBody() async throws {
        let size = 25_000_123
        let file = try FileHandle(forWritingTo: audioURL)
        try file.truncate(atOffset: UInt64(size))
        try file.close()
        let engine = try HostedSpeechEngine(provider: .custom, model: "whisper-1", apiKey: "",
                                            baseURL: "http://localhost/v1", diarize: false)
        _ = try await engine.transcribe(audioURL: audioURL, language: nil) { request in
            XCTAssertNil(request.httpBody)
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 128 * 1024)
            var total = 0
            var first = Data()
            var last = Data()
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else {
                    XCTAssertEqual(count, 0)
                    break
                }
                if first.isEmpty { first = Data(buffer.prefix(count)) }
                last = Data(buffer.prefix(count))
                total += count
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), String(total))
            let boundary = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: "boundary=").last)
            let header = try XCTUnwrap(first.range(of: self.bytes)?.lowerBound)
            let trailer = Data("\r\n--\(boundary)--\r\n".utf8)
            XCTAssertEqual(total, header + size + trailer.count)
            XCTAssertTrue(last.suffix(trailer.count).elementsEqual(trailer))
            return Data(#"{"text":"Test"}"#.utf8)
        }
    }

    func testCancellationBeforeSendingOrAfterResponse() async throws {
        let engine = try HostedSpeechEngine(provider: .openAI, model: "whisper-1", apiKey: "dummy")
        let url = try XCTUnwrap(audioURL)
        for cancelBeforeSending in [true, false] {
            let job = Task {
                if cancelBeforeSending { withUnsafeCurrentTask { $0?.cancel() } }
                return try await engine.transcribe(audioURL: url, language: nil) { _ in
                    XCTAssertFalse(cancelBeforeSending)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return Data(#"{"text":"ignored"}"#.utf8)
                }
            }
            do {
                _ = try await job.value
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }
    }

    func testHTTPFailureOmitsPrivateErrorBodyAndResponseSizeIsBounded() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpeechStubProtocol.self]
        for path in ["denied", "too-large", "success"] {
            let request = URLRequest(url: URL(string: "https://speech.invalid/" + path)!)
            do {
                let data = try await HostedSpeechEngine.send(request, configuration: config)
                XCTAssertEqual(path, "success")
                XCTAssertEqual(String(decoding: data, as: UTF8.self), "synthetic response")
            } catch HostedSpeechError.http(let status) {
                XCTAssertEqual(path, "denied")
                XCTAssertEqual(status, 401)
                XCTAssertFalse(HostedSpeechError.http(status).localizedDescription.contains("private"))
            } catch HostedSpeechError.largeResponse {
                XCTAssertEqual(path, "too-large")
            }
        }
    }
}

private final class SpeechStubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let status = url.path == "/denied" ? 401 : 200
        let headers = url.path == "/too-large" ? ["Content-Length": "20000000"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((status == 401 ? "private key and transcript" : "synthetic response").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
