import Foundation
import os
import Testing
@testable import ClearDictationKit

@Suite("GeminiAudioClient")
struct GeminiAudioClientTests {
    private final class MockGeminiURLProtocol: URLProtocol, @unchecked Sendable {
        typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

        private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

        static func register(id: String, handler: @escaping Handler) {
            handlers.withLock { $0[id] = handler }
        }

        static func unregister(id: String) {
            _ = handlers.withLock { $0.removeValue(forKey: id) }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let id = request.value(forHTTPHeaderField: "X-Mock-ID"),
                  let handler = Self.handlers.withLock({ $0[id] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty {
                    client?.urlProtocol(self, didLoad: data)
                }
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeMockSession(id: String, handler: @escaping MockGeminiURLProtocol.Handler) -> URLSession {
        MockGeminiURLProtocol.register(id: id, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockGeminiURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Mock-ID": id]
        return URLSession(configuration: config)
    }

    private func makeToneWAV(durationSeconds: Double = 1.5) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-tone-\(UUID().uuidString).wav")
        let writer = try AudioWAVWriter(url: url, sampleRate: 16_000)
        let frames = Int(16_000 * durationSeconds)
        var pcm = Data(capacity: frames * 2)
        for i in 0..<frames {
            let t = Double(i) / 16_000.0
            let signal = 0.4 * sin(2.0 * .pi * 440.0 * t)
            let sample = Int16(max(-32767, min(32767, Int(signal * 32767.0))))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        writer.append(pcm16Data: pcm)
        _ = writer.finish()
        return url
    }

    @Test("CleanupProvider.geminiAudio exposes direct-audio metadata and shares the full cloud system prompt")
    func geminiProviderMetadata() {
        #expect(CleanupProvider.activeProviders.contains(.geminiAudio))
        #expect(CleanupProvider.geminiAudio.isGemini == true)
        #expect(CleanupProvider.geminiAudio.isOpenAI == false)
        #expect(CleanupProvider.geminiAudio.requiresBYOKAPIKey == true)
        #expect(CleanupProvider.geminiAudio.usesDirectAudio == true)
        #expect(CleanupProvider.geminiAudio.displayName == "Gemini Audio")
        #expect(ClearDictationConstants.systemPrompt(for: .geminiAudio) == ClearDictationConstants.openAISystemPrompt)
        #expect(GeminiAudioClient.nativeAudioModel == "gemini-helium")
        #expect(GeminiAudioClient.thinkingLevel == "low")
    }

    @Test("buildNativeAudioBody encodes gemini-helium low thinking, M4A inlineData, systemInstruction, and cursor context")
    func nativeAudioRequestBodyStructure() throws {
        var config = DictationConfig.default
        config.provider = .geminiAudio
        config.language = "es"
        config.style = .conciseChat
        config.customInstructionsEnabled = true
        config.customInstructions = "Keep numbers as digits."
        config.vocabulary = ["Shamir": "First name"]
        config.snippets = [DictationSnippet(trigger: "my site", expansion: "https://example.com")]

        let encoded = AudioM4AEncoder.EncodedAudio(
            data: Data([0x00, 0x01, 0x02, 0x03]),
            mimeType: "audio/mp4",
            fileExtension: "m4a"
        )
        let cursor = CursorContext(beforeCursor: "Hola ", afterCursor: " mañana")
        let data = try GeminiAudioClient.buildNativeAudioBody(
            encodedAudio: encoded,
            config: config,
            cursorContext: cursor
        )
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        // System instruction includes editing rules, style, vocabulary, and snippets.
        let sysInstruction = try #require(json["systemInstruction"] as? [String: Any])
        let sysParts = try #require(sysInstruction["parts"] as? [[String: Any]])
        let sysText = try #require(sysParts.first?["text"] as? String)
        #expect(sysText.contains("<style_instructions>"))
        #expect(sysText.contains("Keep numbers as digits."))
        #expect(sysText.contains("\"Shamir\":\"First name\""))
        #expect(sysText.contains("\"my site\":\"https://example.com\""))

        // User content has inline M4A audio + language/cursor instructions.
        let contents = try #require(json["contents"] as? [[String: Any]])
        #expect(contents.count == 1)
        #expect(contents[0]["role"] as? String == "user")
        let parts = try #require(contents[0]["parts"] as? [[String: Any]])
        #expect(parts.count == 2)
        let inlineData = try #require(parts[0]["inlineData"] as? [String: Any])
        #expect(inlineData["mimeType"] as? String == "audio/mp4")
        #expect(inlineData["data"] as? String == "AAECAw==")
        let instructionText = try #require(parts[1]["text"] as? String)
        #expect(instructionText.contains("Spanish"))
        #expect(instructionText.contains("before_cursor: Hola "))
        #expect(instructionText.contains("after_cursor:  mañana"))

        // Thinking config strictly uses thinkingLevel="low" and omits thinkingBudget (which returns 400 on Helium).
        let genConfig = try #require(json["generationConfig"] as? [String: Any])
        let thinkingConfig = try #require(genConfig["thinkingConfig"] as? [String: Any])
        #expect(thinkingConfig["thinkingLevel"] as? String == "low")
        #expect(thinkingConfig["thinkingBudget"] == nil)
    }

    @Test("parseSSEEventData filters thought parts, captures cached tokens, detects safety blocks, and classifies stream errors")
    func sseEventParsing() {
        let mixedChunk = GeminiAudioClient.parseSSEEventData(
            #"{"candidates":[{"content":{"parts":[{"text":"Internal thinking...","thought":true},{"text":"Hello "},{"text":"world."}]}}],"usageMetadata":{"promptTokenCount":2040,"cachedContentTokenCount":1024}}"#
        )
        #expect(mixedChunk.delta == "Hello world.")
        #expect(mixedChunk.cachedTokens == 1024)
        #expect(mixedChunk.blockReason == nil)
        #expect(mixedChunk.error == nil)

        let thoughtOnly = GeminiAudioClient.parseSSEEventData(
            #"{"candidates":[{"content":{"parts":[{"text":"Thinking silently","thought":true}]}}]}"#
        )
        #expect(thoughtOnly.delta == nil)
        #expect(thoughtOnly.error == nil)

        let safetyBlock = GeminiAudioClient.parseSSEEventData(
            #"{"candidates":[{"finishReason":"SAFETY"}]}"#
        )
        #expect(safetyBlock.blockReason == "SAFETY")
        #expect(safetyBlock.delta == nil)

        let promptBlock = GeminiAudioClient.parseSSEEventData(
            #"{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"}}"#
        )
        #expect(promptBlock.blockReason == "PROHIBITED_CONTENT")

        let streamError = GeminiAudioClient.parseSSEEventData(
            #"{"error":{"code":429,"message":"Rate limit exceeded, retry shortly","status":"RESOURCE_EXHAUSTED"}}"#
        )
        #expect(streamError.error == .rateLimited)
    }

    @Test("parseHTTPError distinguishes invalid API keys (including HTTP 400), quota exhaustion, rate limits, and server errors")
    func httpErrorClassification() {
        let invalidKey400 = Data(#"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#.utf8)
        #expect(GeminiAudioClient.parseHTTPError(statusCode: 400, body: invalidKey400) == .invalidAPIKey)

        let unauth401 = Data(#"{"error":{"code":401,"message":"Request had invalid authentication credentials.","status":"UNAUTHENTICATED"}}"#.utf8)
        #expect(GeminiAudioClient.parseHTTPError(statusCode: 401, body: unauth401) == .invalidAPIKey)

        let quota429 = Data(#"{"error":{"code":429,"message":"You exceeded your current quota, please check your plan and billing details.","status":"RESOURCE_EXHAUSTED"}}"#.utf8)
        #expect(GeminiAudioClient.parseHTTPError(statusCode: 429, body: quota429) == .quotaExceeded)

        let rateLimit429 = Data(#"{"error":{"code":429,"message":"Too many requests per minute.","status":"RESOURCE_EXHAUSTED"}}"#.utf8)
        #expect(GeminiAudioClient.parseHTTPError(statusCode: 429, body: rateLimit429) == .rateLimited)

        let arrayWrappedError = Data(#"[{"error":{"code":400,"message":"API key not valid.","status":"INVALID_ARGUMENT"}}]"#.utf8)
        #expect(GeminiAudioClient.parseHTTPError(statusCode: 400, body: arrayWrappedError) == .invalidAPIKey)

        let server503 = Data(#"{"error":{"code":503,"message":"The model is overloaded.","status":"UNAVAILABLE"}}"#.utf8)
        #expect(GeminiAudioClient.parseHTTPError(statusCode: 503, body: server503) == .httpError(503, "The model is overloaded."))
    }

    @Test("validateAPIKey sends GET to gemini-helium model endpoint with x-goog-api-key header")
    func validateAPIKeyRequest() async throws {
        let id = UUID().uuidString
        defer { MockGeminiURLProtocol.unregister(id: id) }

        let capturedHeaders = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let capturedURL = OSAllocatedUnfairLock<String?>(initialState: nil)
        let session = makeMockSession(id: id) { request in
            capturedURL.withLock { $0 = request.url?.absoluteString }
            capturedHeaders.withLock { $0 = request.allHTTPHeaderFields ?? [:] }
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, Data(#"{"name":"models/gemini-helium"}"#.utf8))
        }

        try await GeminiAudioClient.validateAPIKey("  AIza-test-key  ", session: session)
        #expect(capturedURL.withLock { $0 } == "https://generativelanguage.googleapis.com/v1beta/models/gemini-helium")
        #expect(capturedHeaders.withLock { $0["x-goog-api-key"] } == "AIza-test-key")

        await #expect(throws: GeminiClientError.missingAPIKey) {
            try await GeminiAudioClient.validateAPIKey("   ", session: session)
        }
    }

    @Test("transcribeAndCleanAudioStreaming streams SSE chunks, strips thoughts, and normalizes final text")
    func streamingAudioEndToEnd() async throws {
        let wavURL = try makeToneWAV()
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let id = UUID().uuidString
        defer { MockGeminiURLProtocol.unregister(id: id) }

        let sseBody = [
            #"data: {"candidates":[{"content":{"parts":[{"text":"Silent reasoning","thought":true}]}}]}"#,
            "",
            #"data: {"candidates":[{"content":{"parts":[{"text":"Meeting moved to "}]}}]}"#,
            "",
            #"data: {"candidates":[{"content":{"parts":[{"text":"Thursday at 2 PM."}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":2050,"cachedContentTokenCount":1200}}"#,
            "",
        ].joined(separator: "\n")

        let capturedKey = OSAllocatedUnfairLock<String?>(initialState: nil)
        let session = makeMockSession(id: id) { request in
            capturedKey.withLock { $0 = request.value(forHTTPHeaderField: "x-goog-api-key") }
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (resp, Data(sseBody.utf8))
        }

        var config = DictationConfig.default
        config.provider = .geminiAudio
        let partials = OSAllocatedUnfairLock<[String]>(initialState: [])

        let result = try await GeminiAudioClient.transcribeAndCleanAudioStreaming(
            wavURL: wavURL,
            config: config,
            apiKey: "AIza-stream-key",
            session: session,
            onPartialText: { text in partials.withLock { $0.append(text) } }
        )

        #expect(capturedKey.withLock { $0 } == "AIza-stream-key")
        #expect(result.text == "Meeting moved to Thursday at 2 PM.")
        #expect(result.cachedTokens == 1200)
        #expect(!partials.withLock { $0 }.isEmpty)
        #expect(partials.withLock { $0 }.allSatisfy { !$0.contains("Silent reasoning") })
    }

    @Test("GeminiAudioClient expands unexpanded snippets post-decode in audio and text modes without cascading")
    func streamingPostDecodeSnippetFallback() async throws {
        let wavURL = try makeToneWAV()
        defer { try? FileManager.default.removeItem(at: wavURL) }

        // 1. Direct audio mode expands "my info" without cascading into "work email".
        let audioID = UUID().uuidString
        defer { MockGeminiURLProtocol.unregister(id: audioID) }
        let audioSSE = [
            #"data: {"candidates":[{"content":{"parts":[{"text":"Please share my info "}]}}]}"#,
            "",
            #"data: {"candidates":[{"content":{"parts":[{"text":"today."}]},"finishReason":"STOP"}]}"#,
            "",
        ].joined(separator: "\n")
        let audioSession = makeMockSession(id: audioID) { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (resp, Data(audioSSE.utf8))
        }

        var config = DictationConfig.default
        config.provider = .geminiAudio
        config.snippets = [
            DictationSnippet(trigger: "my info", expansion: "contact work email"),
            DictationSnippet(trigger: "work email", expansion: "boss@example.com"),
            DictationSnippet(trigger: "office wifi", expansion: "VeltrixGuest / Pass: Clear2026!"),
        ]
        let partials = OSAllocatedUnfairLock<[String]>(initialState: [])
        let audioResult = try await GeminiAudioClient.transcribeAndCleanAudioStreaming(
            wavURL: wavURL,
            config: config,
            apiKey: "AIza-test",
            session: audioSession,
            onPartialText: { text in partials.withLock { $0.append(text) } }
        )
        #expect(partials.withLock { $0.last } == "Please share my info today.")
        #expect(audioResult.text == "Please share contact work email today.")

        // 2. Text cleanup mode expands hyphenated trigger "office Wi-Fi" and respects rawTranscript scope.
        let textID = UUID().uuidString
        defer { MockGeminiURLProtocol.unregister(id: textID) }
        let textSSE = [
            #"data: {"candidates":[{"content":{"parts":[{"text":"Here is the office Wi-Fi."}]},"finishReason":"STOP"}]}"#,
            "",
        ].joined(separator: "\n")
        let textSession = makeMockSession(id: textID) { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (resp, Data(textSSE.utf8))
        }

        let textResult = try await GeminiAudioClient.cleanTextStreaming(
            "here is the office wi-fi",
            config: config,
            apiKey: "AIza-test",
            session: textSession
        )
        #expect(textResult.text == "Here is the VeltrixGuest / Pass: Clear2026!.")
    }
}
