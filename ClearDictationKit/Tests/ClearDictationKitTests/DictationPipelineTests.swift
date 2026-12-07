import Foundation
import os
import Testing
@testable import ClearDictationKit

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func register(id: String, handler: @escaping Handler) {
        lock.withLock { $0[id] = handler }
    }

    static func unregister(id: String) {
        lock.withLock { _ = $0.removeValue(forKey: id) }
    }

    static func makeSession(id: String) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Mock-Session-ID": id]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let sessionID = request.value(forHTTPHeaderField: "X-Mock-Session-ID") ?? ""
        let handler = Self.lock.withLock { $0[sessionID] }

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        // URLSession converts httpBody into httpBodyStream when passing to URLProtocol.
        var normalizedRequest = request
        if normalizedRequest.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count > 0 {
                    collected.append(buffer, count: count)
                } else {
                    break
                }
            }
            normalizedRequest.httpBody = collected
        }

        do {
            let (response, data) = try handler(normalizedRequest)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("DictationPipeline")
struct DictationPipelineTests {
    private func jsonObject(from data: Data?) throws -> [String: Any] {
        let body = try #require(data)
        return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    // MARK: - Groq Request Builder

    @Test("Builds Groq multipart request with sorted vocabulary prompt")
    func groqRequestWithVocabulary() throws {
        let pipeline = DictationPipeline()
        var config = DictationConfig.default
        config.language = "en"
        config.vocabulary = [
            "Sophie": "My wife",
            "Astrid": "My daughter",
            "Oso": "My dog",
        ]

        let request = pipeline.makeGroqRequest(
            wavData: Data(repeating: 0x42, count: 64),
            filename: "clip.wav",
            config: config,
            apiKey: "gsk_test_123",
            boundary: "TestBoundary"
        )

        #expect(request.url?.absoluteString == "https://api.groq.com/openai/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer gsk_test_123")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=TestBoundary")

        let bodyData = try #require(request.httpBody)
        let bodyString = try #require(String(data: bodyData, encoding: .utf8))
        #expect(bodyString.contains("name=\"file\"; filename=\"clip.wav\""))
        #expect(bodyString.contains("Content-Type: audio/wav"))
        #expect(bodyString.contains("name=\"model\"\r\n\r\nwhisper-large-v3"))
        #expect(bodyString.contains("name=\"language\"\r\n\r\nen"))
        #expect(bodyString.contains("name=\"temperature\"\r\n\r\n0"))
        #expect(bodyString.contains("name=\"response_format\"\r\n\r\nverbose_json"))
        #expect(bodyString.contains("name=\"prompt\"\r\n\r\nNames and spellings: Astrid, Oso, Sophie."))
    }

    @Test("Omits Groq prompt field when vocabulary is empty")
    func groqRequestOmitsPromptWhenVocabularyEmpty() throws {
        let pipeline = DictationPipeline()
        var config = DictationConfig.default
        config.vocabulary = [:]

        let request = pipeline.makeGroqRequest(
            wavData: Data(repeating: 0x01, count: 64),
            config: config,
            apiKey: "gsk_test_123",
            boundary: "TestBoundary"
        )

        let bodyData = try #require(request.httpBody)
        let bodyString = try #require(String(data: bodyData, encoding: .utf8))
        #expect(!bodyString.contains("name=\"prompt\""))
    }

    // MARK: - OpenAI Request Builder

    @Test("Builds OpenAI Responses request with fast tier and explicit prompt caching")
    func openAIRequestCachedFast() throws {
        let pipeline = DictationPipeline()
        var config = DictationConfig.default
        config.provider = .openAI
        config.model = "gpt-6.1-sol"
        config.openAIServiceTier = .fast
        config.reasoningEffort = .medium
        config.enablePromptCache = true
        config.vocabulary = ["Oso": "My dog", "Astrid": "My daughter"]

        let request = try pipeline.makeOpenAIRequest(
            rawTranscript: "Um walk also at 5",
            config: config,
            apiKey: "sk-test-openai"
        )

        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-openai")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let json = try jsonObject(from: request.httpBody)
        #expect(json["model"] as? String == "gpt-6.1-sol")
        #expect(json["service_tier"] as? String == "fast")
        #expect((json["reasoning"] as? [String: String])?["effort"] == "medium")
        #expect(json["max_output_tokens"] as? Int == 8000)
        #expect(json["store"] as? Bool == false)
        #expect(json["prompt_cache_key"] as? String == "dictation-sol-fast-medium-v1")

        let cacheOptions = try #require(json["prompt_cache_options"] as? [String: String])
        #expect(cacheOptions["mode"] == "explicit")
        #expect(cacheOptions["ttl"] == "30m")

        let input = try #require(json["input"] as? [[String: Any]])
        #expect(input.count == 2)
        #expect(input[0]["role"] as? String == "developer")
        #expect(input[1]["role"] as? String == "user")

        let devContent = try #require((input[0]["content"] as? [[String: Any]])?.first)
        #expect(devContent["type"] as? String == "input_text")
        let devText = try #require(devContent["text"] as? String)
        #expect(devText.hasPrefix(ClearDictationConstants.defaultSystemPrompt))
        #expect(devText.contains("<vocabulary>\n{\"Astrid\":\"My daughter\",\"Oso\":\"My dog\"}\n</vocabulary>"))
        #expect((devContent["prompt_cache_breakpoint"] as? [String: String])?["mode"] == "explicit")

        let userContent = try #require((input[1]["content"] as? [[String: Any]])?.first)
        #expect(userContent["type"] as? String == "input_text")
        let userText = try #require(userContent["text"] as? String)
        #expect(userText == "<transcript>\nUm walk also at 5\n</transcript>")
    }

    @Test("Omits OpenAI service_tier and prompt cache fields when standard and uncached")
    func openAIRequestStandardUncached() throws {
        let pipeline = DictationPipeline()
        var config = DictationConfig.default
        config.openAIServiceTier = .standard
        config.enablePromptCache = false
        config.reasoningEffort = .low

        let request = try pipeline.makeOpenAIRequest(
            rawTranscript: "Hello world",
            config: config,
            apiKey: "sk-test"
        )

        let json = try jsonObject(from: request.httpBody)
        #expect(json["service_tier"] == nil)
        #expect(json["prompt_cache_key"] == nil)
        #expect(json["prompt_cache_options"] == nil)
        #expect((json["reasoning"] as? [String: String])?["effort"] == "low")

        let input = try #require(json["input"] as? [[String: Any]])
        let devContent = try #require((input[0]["content"] as? [[String: Any]])?.first)
        #expect(devContent["prompt_cache_breakpoint"] == nil)
    }

    // MARK: - Anthropic Request Builder

    @Test("Builds Anthropic Messages request with adaptive thinking, stop sequence, and ephemeral cache")
    func anthropicRequestBuilder() throws {
        let pipeline = DictationPipeline()
        var config = DictationConfig.default
        config.provider = .anthropic
        config.model = "claude-sonnet-5-5"
        config.reasoningEffort = .high
        config.enablePromptCache = true

        let request = try pipeline.makeAnthropicRequest(
            rawTranscript: "Testing one two",
            config: config,
            apiKey: "sk-ant-test"
        )

        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let json = try jsonObject(from: request.httpBody)
        #expect(json["model"] as? String == "claude-sonnet-5-5")
        #expect(json["max_tokens"] as? Int == 8000)
        #expect((json["thinking"] as? [String: String])?["type"] == "adaptive")
        #expect((json["output_config"] as? [String: String])?["effort"] == "high")
        #expect(json["stop_sequences"] as? [String] == ["</output>"])

        let system = try #require((json["system"] as? [[String: Any]])?.first)
        #expect(system["type"] as? String == "text")
        #expect((system["cache_control"] as? [String: String])?["type"] == "ephemeral")

        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect(messages.count == 1)
        #expect(messages[0]["role"] as? String == "user")
        #expect(messages[0]["content"] as? String == "<transcript>\nTesting one two\n</transcript>")
    }

    @Test("Omits Anthropic cache_control when prompt cache is disabled")
    func anthropicRequestUncached() throws {
        let pipeline = DictationPipeline()
        var config = DictationConfig.default
        config.provider = .anthropic
        config.model = "claude-sonnet-5-5"
        config.enablePromptCache = false

        let request = try pipeline.makeAnthropicRequest(
            rawTranscript: "Hello",
            config: config,
            apiKey: "sk-ant-test"
        )

        let json = try jsonObject(from: request.httpBody)
        let system = try #require((json["system"] as? [[String: Any]])?.first)
        #expect(system["cache_control"] == nil)
    }

    // MARK: - Gemini Request Builder

    @Test("Builds Gemini generateContent request with systemInstruction and transcript")
    func geminiRequestBuilder() throws {
        let pipeline = DictationPipeline()
        var config = DictationConfig.default
        config.provider = .gemini
        config.model = "gemini-2.5-flash"

        let request = try pipeline.makeGeminiRequest(
            rawTranscript: "Send the deck by 3",
            config: config,
            apiKey: "AIza-test-key"
        )

        #expect(
            request.url?.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent"
        )
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIza-test-key")
        #expect(request.httpMethod == "POST")

        let json = try jsonObject(from: request.httpBody)
        let sysInstruction = try #require(json["systemInstruction"] as? [String: Any])
        let sysParts = try #require(sysInstruction["parts"] as? [[String: String]])
        #expect(sysParts.first?["text"]?.contains("<vocabulary>") == true)

        let contents = try #require(json["contents"] as? [[String: Any]])
        let userParts = try #require(contents.first?["parts"] as? [[String: String]])
        #expect(userParts.first?["text"] == "<transcript>\nSend the deck by 3\n</transcript>")
    }

    // MARK: - Mocked End-to-End Execution

    @Test("Runs full Groq + OpenAI pipeline with stage callbacks and cached token extraction")
    func fullRunOpenAI() async throws {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            if url.host == "api.groq.com" {
                let body = Data(#"{"text":"Um tell the team standup is at 9, wait make it 9:30."}"#.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, body)
            }
            if url.host == "api.openai.com" {
                let responseJSON = """
                {
                  "id": "resp_123",
                  "status": "completed",
                  "output": [
                    { "type": "reasoning", "summary": [] },
                    {
                      "type": "message",
                      "role": "assistant",
                      "content": [
                        { "type": "output_text", "text": "Reasoning draft...\\n<output>Tell the team standup is at 9:30.</output>" }
                      ]
                    }
                  ],
                  "usage": {
                    "input_tokens": 1113,
                    "input_tokens_details": { "cached_tokens": 1080 },
                    "output_tokens": 42
                  }
                }
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(responseJSON.utf8))
            }
            throw URLError(.unsupportedURL)
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pipeline-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        writer.append(pcm16Data: Data(repeating: 0x05, count: 640))
        _ = writer.finish()

        let stages = OSAllocatedUnfairLock<[PipelineStage]>(initialState: [])
        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.run(
            wavURL: tempURL,
            config: .default,
            keys: APIKeys(groq: "gsk_live", openAI: "sk_live"),
            onStage: { stage in
                stages.withLock { $0.append(stage) }
            }
        )

        #expect(stages.withLock { $0 } == [.transcribing, .cleaningUp])
        #expect(result.rawTranscript == "Um tell the team standup is at 9, wait make it 9:30.")
        #expect(result.cleanedText == "Tell the team standup is at 9:30.")
        #expect(result.cachedInputTokens == 1080)
        #expect(result.transcriptionMs >= 0)
        #expect(result.cleanupMs >= 0)
    }

    @Test("Anthropic retries once on claude-sonnet-5 when claude-sonnet-5-5 fails")
    func anthropicFallbackOnError() async throws {
        let sessionID = UUID().uuidString
        let requestedModels = OSAllocatedUnfairLock<[String]>(initialState: [])

        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let model = try #require(json["model"] as? String)
            requestedModels.withLock { $0.append(model) }

            if model == "claude-sonnet-5-5" {
                let err = Data(#"{"error":{"message":"Overloaded"}}"#.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 529, httpVersion: nil, headerFields: nil)!
                return (resp, err)
            }

            let ok = """
            {
              "stop_reason": "stop_sequence",
              "content": [
                { "type": "thinking", "thinking": "Checking..." },
                { "type": "text", "text": "<output>Fallback succeeded." }
              ],
              "usage": { "input_tokens": 50, "cache_read_input_tokens": 1800, "output_tokens": 12 }
            }
            """
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(ok.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        var config = DictationConfig.default
        config.provider = .anthropic
        config.model = "claude-sonnet-5-5"

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.cleanupTranscript("fallback test", config: config, apiKey: "sk-ant-test")

        #expect(requestedModels.withLock { $0 } == ["claude-sonnet-5-5", "claude-sonnet-5"])
        #expect(result.text == "Fallback succeeded.")
        #expect(result.cachedTokens == 1800)
    }

    @Test("Anthropic retries once on claude-sonnet-5 when claude-sonnet-5-5 truncates with max_tokens")
    func anthropicFallbackOnTruncation() async throws {
        let sessionID = UUID().uuidString
        let requestedModels = OSAllocatedUnfairLock<[String]>(initialState: [])

        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let model = try #require(json["model"] as? String)
            requestedModels.withLock { $0.append(model) }

            if model == "claude-sonnet-5-5" {
                let truncated = """
                {
                  "stop_reason": "max_tokens",
                  "content": [
                    { "type": "text", "text": "<output>Truncated half" }
                  ],
                  "usage": { "input_tokens": 50, "cache_read_input_tokens": 0, "output_tokens": 8000 }
                }
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(truncated.utf8))
            }

            let ok = """
            {
              "stop_reason": "stop_sequence",
              "content": [
                { "type": "text", "text": "<output>Complete sentence." }
              ],
              "usage": { "input_tokens": 50, "cache_read_input_tokens": 900, "output_tokens": 20 }
            }
            """
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(ok.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        var config = DictationConfig.default
        config.provider = .anthropic
        config.model = "claude-sonnet-5-5"

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.cleanupTranscript("truncation test", config: config, apiKey: "sk-ant-test")

        #expect(requestedModels.withLock { $0 } == ["claude-sonnet-5-5", "claude-sonnet-5"])
        #expect(result.text == "Complete sentence.")
        #expect(result.cachedTokens == 900)
    }

    @Test("Gemini parses response and skips thought parts")
    func geminiResponseParsing() async throws {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            let responseJSON = """
            {
              "candidates": [
                {
                  "content": {
                    "parts": [
                      { "thought": true, "text": "<output>Internal draft</output>" },
                      { "text": "<output>Final Gemini message.</output>" }
                    ]
                  }
                }
              ],
              "usageMetadata": {
                "cachedContentTokenCount": 512
              }
            }
            """
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(responseJSON.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        var config = DictationConfig.default
        config.provider = .gemini
        config.model = "gemini-2.5-flash"

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.cleanupTranscript("um final gemini message", config: config, apiKey: "AIza-key")

        #expect(result.text == "Final Gemini message.")
        #expect(result.cachedTokens == 512)
    }

    @Test("Validates missing keys and empty audio before network requests")
    func validatesPreconditions() async {
        let pipeline = DictationPipeline()
        let missingFile = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).wav")

        await #expect(throws: DictationPipelineError.missingGroqKey) {
            _ = try await pipeline.run(wavURL: missingFile, config: .default, keys: APIKeys(groq: "", openAI: "sk"))
        }

        await #expect(throws: DictationPipelineError.missingCleanupKey(.openAI)) {
            _ = try await pipeline.run(wavURL: missingFile, config: .default, keys: APIKeys(groq: "gsk", openAI: "  "))
        }

        await #expect(throws: DictationPipelineError.emptyAudio) {
            _ = try await pipeline.transcribeAudio(wavURL: missingFile, config: .default, groqAPIKey: "gsk")
        }
    }

    @Test("Verifies Groq and cleanup API keys via lightweight models endpoints")
    func verifiesAPIKeys() async {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            if url.host == "api.groq.com" {
                let ok = request.value(forHTTPHeaderField: "Authorization") == "Bearer gsk_good"
                let resp = HTTPURLResponse(url: url, statusCode: ok ? 200 : 401, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"data":[]}"#.utf8))
            }
            if url.host == "generativelanguage.googleapis.com" {
                let ok = request.value(forHTTPHeaderField: "x-goog-api-key") == "AIza_good"
                let resp = HTTPURLResponse(url: url, statusCode: ok ? 200 : 403, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"models":[]}"#.utf8))
            }
            throw URLError(.unsupportedURL)
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let goodGroq = await pipeline.verifyGroqKey("gsk_good")
        #expect(goodGroq.isValid == true)

        let badGroq = await pipeline.verifyGroqKey("gsk_bad")
        #expect(badGroq.isValid == false)
        #expect(badGroq.detail == "Invalid API key")

        let goodGemini = await pipeline.verifyCleanupKey(provider: .gemini, apiKey: "AIza_good")
        #expect(goodGemini.isValid == true)

        let emptyOpenAI = await pipeline.verifyCleanupKey(provider: .openAI, apiKey: "   ")
        #expect(emptyOpenAI.isValid == false)
    }

    @Test("Injects style preset and custom instructions before locked OUTPUT FORMAT contract")
    func twoLayerPromptComposition() {
        let pipeline = DictationPipeline()

        // Natural Clean + empty custom instructions stays byte-for-byte identical to core prompt
        let defaultPrefix = pipeline.buildStaticPrefix(config: .default)
        #expect(!defaultPrefix.contains("<style_instructions>"))
        #expect(defaultPrefix.hasPrefix(ClearDictationConstants.defaultSystemPrompt))

        // Style + custom instructions are injected BEFORE OUTPUT FORMAT so <output> contract stays last
        var styled = DictationConfig.default
        styled.style = .conciseChat
        styled.customInstructions = "Never use em-dashes. Use UK spelling."

        let styledPrefix = pipeline.buildStaticPrefix(config: styled)
        let styleRange = styledPrefix.range(of: "<style_instructions>")
        let outputFormatRange = styledPrefix.range(of: "OUTPUT FORMAT:")

        #expect(styleRange != nil)
        #expect(outputFormatRange != nil)
        #expect(styleRange!.lowerBound < outputFormatRange!.lowerBound)
        #expect(styledPrefix.contains("Never use em-dashes. Use UK spelling."))
        #expect(styledPrefix.contains("chat apps"))
    }

    // MARK: - Silence Gate & Whisper Hallucination Filtering

    @Test("Rejects silent WAV locally before sending any network request to Groq")
    func rejectsSilentAudioLocally() async throws {
        let sessionID = UUID().uuidString
        let networkCalled = OSAllocatedUnfairLock<Bool>(initialState: false)

        MockURLProtocol.register(id: sessionID) { request in
            networkCalled.withLock { $0 = true }
            let url = try #require(request.url)
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"text":"Subtitles by the Amara.org community"}"#.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("silence-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        // 1 second of near-zero room silence (amplitude ~0.001)
        writer.append(pcm16Data: Data(repeating: 0x00, count: 32_000))
        _ = writer.finish()

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        await #expect(throws: DictationPipelineError.emptyTranscript) {
            _ = try await pipeline.transcribeAudio(wavURL: tempURL, config: .default, groqAPIKey: "gsk_live")
        }
        #expect(networkCalled.withLock { $0 } == false)
    }

    @Test("Filters out Whisper verbose_json hallucinations and high no_speech_prob segments")
    func filtersWhisperHallucinations() async throws {
        let sessionID = UUID().uuidString
        let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)

        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            let current = callIndex.withLock { value -> Int in
                value += 1
                return value
            }

            let responseJSON: String
            switch current {
            case 1:
                // Classic silent Amara hallucination with high no_speech_prob
                responseJSON = """
                {
                  "text": " Subtitles by the Amara.org community",
                  "segments": [
                    { "text": " Subtitles by the Amara.org community", "no_speech_prob": 0.91, "avg_logprob": -0.85 }
                  ]
                }
                """
            case 2:
                // Real speech followed by trailing silent hallucination segment
                responseJSON = """
                {
                  "text": "Meet me at five. Subtitles by the Amara.org community",
                  "segments": [
                    { "text": "Meet me at five.", "no_speech_prob": 0.04, "avg_logprob": -0.18 },
                    { "text": "Subtitles by the Amara.org community", "no_speech_prob": 0.78, "avg_logprob": -0.95 }
                  ]
                }
                """
            default:
                // Genuine loud speech saying "Thank you for watching." with low no_speech_prob should pass!
                responseJSON = """
                {
                  "text": "Thank you for watching.",
                  "segments": [
                    { "text": "Thank you for watching.", "no_speech_prob": 0.03, "avg_logprob": -0.15 }
                  ]
                }
                """
            }

            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(responseJSON.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("audible-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        // Audible audio (0x1010 = 4112 -> ~0.125 amplitude)
        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        writer.append(pcm16Data: Data(repeating: 0x10, count: 6400))
        _ = writer.finish()

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))

        await #expect(throws: DictationPipelineError.emptyTranscript) {
            _ = try await pipeline.transcribeAudio(wavURL: tempURL, config: .default, groqAPIKey: "gsk_live")
        }

        let strippedTrailing = try await pipeline.transcribeAudio(wavURL: tempURL, config: .default, groqAPIKey: "gsk_live")
        #expect(strippedTrailing == "Meet me at five.")

        let keptGenuine = try await pipeline.transcribeAudio(wavURL: tempURL, config: .default, groqAPIKey: "gsk_live")
        #expect(keptGenuine == "Thank you for watching.")
    }

    // MARK: - 1-Key Engines (Gemini 3.5 Transcribe, Gemini 4 Hydrogen Native Audio, OpenAI gpt-transcribe)

    @Test("APIKeys.isReady(for config:) unlocks 1-key Google and 1-key OpenAI setups without Groq")
    func oneKeyReadiness() {
        var geminiTranscribeConfig = DictationConfig.default
        geminiTranscribeConfig.transcriptionEngine = .geminiTranscribe
        #expect(APIKeys(gemini: "AIza_test").isReady(for: geminiTranscribeConfig) == true)
        #expect(APIKeys(openAI: "sk_test").isReady(for: geminiTranscribeConfig) == false)

        var geminiAudioConfig = DictationConfig.default
        geminiAudioConfig.transcriptionEngine = .geminiNativeAudio
        #expect(APIKeys(gemini: "AIza_test").isReady(for: geminiAudioConfig) == true)

        var openAIOnlyConfig = DictationConfig.default
        openAIOnlyConfig.transcriptionEngine = .openAITranscribe
        openAIOnlyConfig.provider = .openAI
        #expect(APIKeys(openAI: "sk_test").isReady(for: openAIOnlyConfig) == true)
        #expect(APIKeys(groq: "gsk_test").isReady(for: openAIOnlyConfig) == false)

        var groqConfig = DictationConfig.default
        groqConfig.transcriptionEngine = .groqWhisper
        groqConfig.provider = .openAI
        #expect(APIKeys(openAI: "sk_test").isReady(for: groqConfig) == false)
        #expect(APIKeys(groq: "gsk_test", openAI: "sk_test").isReady(for: groqConfig) == true)
    }

    @Test("Runs 1-hop Gemini 3.5 Transcribe via Interactions API with inline WAV and custom_vocabulary")
    func geminiTranscribeOneHop() async throws {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            #expect(url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIza_live")

            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["model"] as? String == "gemini-3.5-transcribe")
            let genCfg = try #require(json["generation_config"] as? [String: Any])
            let trCfg = try #require(genCfg["transcription_config"] as? [String: Any])
            #expect((trCfg["mode"] as? [String: String])?["type"] == "smart")
            #expect((trCfg["custom_vocabulary"] as? [String])?.contains("Oso") == true)

            let responseJSON = """
            {
              "status": "completed",
              "steps": [
                {
                  "type": "model_output",
                  "content": [
                    { "type": "text", "text": "Remind Sophie to walk Oso." }
                  ]
                }
              ],
              "usage": { "total_input_tokens": 210, "total_output_tokens": 12, "total_cached_tokens": 0 }
            }
            """
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(responseJSON.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gem-tr-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        writer.append(pcm16Data: Data(repeating: 0x10, count: 3200))
        _ = writer.finish()

        var config = DictationConfig.default
        config.transcriptionEngine = .geminiTranscribe
        config.vocabulary = ["Oso": "My dog", "Sophie": "My wife"]

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.run(
            wavURL: tempURL,
            config: config,
            keys: APIKeys(gemini: "AIza_live")
        )

        #expect(result.cleanedText == "Remind Sophie to walk Oso.")
        #expect(result.cleanupMs == 0)
    }

    @Test("Runs 1-hop Gemini 4 Hydrogen native audio with system prompt and output extraction")
    func geminiNativeAudioOneHop() async throws {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            #expect(url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-4-hydrogen:generateContent")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIza_live")

            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let contents = try #require(json["contents"] as? [[String: Any]])
            let parts = try #require(contents.first?["parts"] as? [[String: Any]])
            let inlineData = try #require(parts.first?["inlineData"] as? [String: String])
            #expect(inlineData["mimeType"] == "audio/wav")

            let responseJSON = """
            {
              "candidates": [
                {
                  "content": {
                    "parts": [
                      { "thought": true, "text": "Checking self-correction..." },
                      { "text": "<output>Tell the team standup is at 9:30.</output>" }
                    ]
                  }
                }
              ],
              "usageMetadata": { "cachedContentTokenCount": 420 }
            }
            """
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(responseJSON.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gem-aud-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        writer.append(pcm16Data: Data(repeating: 0x10, count: 3200))
        _ = writer.finish()

        var config = DictationConfig.default
        config.transcriptionEngine = .geminiNativeAudio
        config.provider = .gemini
        config.model = "gemini-4-hydrogen"

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.run(
            wavURL: tempURL,
            config: config,
            keys: APIKeys(gemini: "AIza_live")
        )

        #expect(result.cleanedText == "Tell the team standup is at 9:30.")
        #expect(result.cachedInputTokens == 420)
        #expect(result.cleanupMs == 0)
    }

    @Test("Runs 1-key OpenAI gpt-transcribe + gpt-6.2-sol pipeline without Groq")
    func openAIOneKeyPipeline() async throws {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            if url.path == "/v1/audio/transcriptions" {
                let bodyString = String(decoding: try #require(request.httpBody), as: UTF8.self)
                #expect(bodyString.contains("gpt-transcribe"))
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"text":"Um tell Sophie hi"}"#.utf8))
            }
            if url.path == "/v1/responses" {
                let respJSON = """
                {
                  "output": [
                    {
                      "type": "message",
                      "content": [
                        { "type": "output_text", "text": "<output>Tell Sophie hi.</output>" }
                      ]
                    }
                  ],
                  "usage": { "input_tokens_details": { "cached_tokens": 900 } }
                }
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(respJSON.utf8))
            }
            throw URLError(.unsupportedURL)
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("oai-1key-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        writer.append(pcm16Data: Data(repeating: 0x10, count: 3200))
        _ = writer.finish()

        var config = DictationConfig.default
        config.transcriptionEngine = .openAITranscribe
        config.provider = .openAI
        config.model = "gpt-6.2-sol"

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.run(
            wavURL: tempURL,
            config: config,
            keys: APIKeys(openAI: "sk_live")
        )

        #expect(result.rawTranscript == "Um tell Sophie hi")
        #expect(result.cleanedText == "Tell Sophie hi.")
        #expect(result.cachedInputTokens == 900)
    }

    @Test("On-device STT runs local transcriber then cloud cleanup with 1 cleanup key")
    func onDeviceSTTWithCloudCleanup() async throws {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { request in
            let url = try #require(request.url)
            #expect(url.path == "/v1/responses")
            let respJSON = """
            {
              "output": [
                {
                  "type": "message",
                  "content": [
                    { "type": "output_text", "text": "<output>Tell Sophie to walk Oso at 5.</output>" }
                  ]
                }
              ],
              "usage": { "input_tokens_details": { "cached_tokens": 1100 } }
            }
            """
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(respJSON.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-stt-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        writer.append(pcm16Data: Data(repeating: 0x10, count: 3200))
        _ = writer.finish()

        var config = DictationConfig.default
        config.transcriptionEngine = .cohereNano
        config.provider = .openAI
        config.model = "gpt-6.2-sol"

        #expect(APIKeys(openAI: "sk_live").isReady(for: config))
        #expect(!APIKeys(groq: "gsk_only").isReady(for: config))

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.run(
            wavURL: tempURL,
            config: config,
            keys: APIKeys(openAI: "sk_live"),
            localTranscriber: { _, _ in "Um tell Sophie to walk Oso at five" }
        )

        #expect(result.rawTranscript == "Um tell Sophie to walk Oso at five")
        #expect(result.cleanedText == "Tell Sophie to walk Oso at 5.")
        #expect(!result.usedOfflineFallback)
        #expect(result.cachedInputTokens == 1100)
    }

    @Test("On-device STT falls back to raw transcript when offline")
    func onDeviceSTTOfflineFallback() async throws {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { _ in
            throw URLError(.notConnectedToInternet)
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-offline-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        writer.append(pcm16Data: Data(repeating: 0x10, count: 3200))
        _ = writer.finish()

        var config = DictationConfig.default
        config.transcriptionEngine = .appleSpeech
        config.provider = .openAI
        config.model = "gpt-6.2-sol"

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        let result = try await pipeline.run(
            wavURL: tempURL,
            config: config,
            keys: APIKeys(openAI: "sk_live"),
            localTranscriber: { _, _ in "Pick up milk on the way home." }
        )

        #expect(result.rawTranscript == "Pick up milk on the way home.")
        #expect(result.cleanedText == "Pick up milk on the way home.")
        #expect(result.usedOfflineFallback)
        #expect(result.cleanupMs == 0)
    }

    @Test("On-device STT surfaces HTTP 401 auth errors instead of silently falling back")
    func onDeviceSTTSurfacesAuthError() async throws {
        let sessionID = UUID().uuidString
        MockURLProtocol.register(id: sessionID) { request in
            let resp = HTTPURLResponse(url: try #require(request.url), statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"error":{"message":"Invalid API key"}}"#.utf8))
        }
        defer { MockURLProtocol.unregister(id: sessionID) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-auth-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let writer = try AudioWAVWriter(url: tempURL, sampleRate: 16_000)
        writer.append(pcm16Data: Data(repeating: 0x10, count: 3200))
        _ = writer.finish()

        var config = DictationConfig.default
        config.transcriptionEngine = .appleSpeech
        config.provider = .openAI

        let pipeline = DictationPipeline(session: MockURLProtocol.makeSession(id: sessionID))
        do {
            _ = try await pipeline.run(
                wavURL: tempURL,
                config: config,
                keys: APIKeys(openAI: "sk_bad"),
                localTranscriber: { _, _ in "Hello world" }
            )
            Issue.record("Expected HTTP 401 error to be thrown")
        } catch let error as DictationPipelineError {
            if case .httpError(_, let statusCode, _) = error {
                #expect(statusCode == 401)
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("CohereNanoModelStore language token mapping and LoadGuard crash detection")
    func cohereNanoStoreAndLoadGuard() {
        #expect(CohereNanoModelStore.tokenID(for: "en") == 62)
        #expect(CohereNanoModelStore.tokenID(for: "en-US") == 62)
        #expect(CohereNanoModelStore.tokenID(for: "es-MX") == 169)
        #expect(CohereNanoModelStore.tokenID(for: "auto") == CohereNanoModelStore.autoLanguageTokenID)
        #expect(CohereNanoModelStore.tokenID(for: "sv") == CohereNanoModelStore.autoLanguageTokenID)

        let guardPrefix = "test.cohereNano.guard.\(UUID().uuidString)"
        let loadGuard = CohereNanoLoadGuard(suiteName: nil, keyPrefix: guardPrefix)
        defer { loadGuard.reset() }

        #expect(!loadGuard.lastLoadWasInterrupted)
        loadGuard.beginLoad()
        // Simulate process killed mid-load before finishLoad is called
        loadGuard.noteLaunch()
        #expect(loadGuard.lastLoadWasInterrupted)
        loadGuard.finishLoad(succeeded: true)
        #expect(!loadGuard.lastLoadWasInterrupted)
    }

    @Test("CohereNanoFrontend silence check, chunk splitting, and transcript joining")
    func cohereNanoFrontendHelpers() {
        let silent = [Float](repeating: 0, count: 1600)
        #expect(CohereNanoFrontend.isSilent(silent[...]))

        let loud = (0..<1600).map { Float(sin(Double($0) * 0.1)) * 0.2 }
        #expect(!CohereNanoFrontend.isSilent(loud[...]))

        let joined = CohereNanoFrontend.joinTranscripts(["Hello there,", "how are you?"])
        #expect(joined == "Hello there, how are you?")
    }
}
