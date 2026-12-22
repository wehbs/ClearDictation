import Foundation
import os
import Testing
@testable import ClearDictationKit

@Suite("OpenAIResponsesClient & AudioM4AEncoder")
struct OpenAIResponsesClientTests {
    private final class MockOpenAIURLProtocol: URLProtocol, @unchecked Sendable {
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

    private func makeMockSession(id: String, handler: @escaping MockOpenAIURLProtocol.Handler) -> URLSession {
        MockOpenAIURLProtocol.register(id: id, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockOpenAIURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Mock-ID": id]
        return URLSession(configuration: config)
    }

    private func makeToneWAV(durationSeconds: Double = 2.0) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("openai-tone-\(UUID().uuidString).wav")
        let writer = try AudioWAVWriter(url: url, sampleRate: 16_000)
        let frames = Int(16_000 * durationSeconds)
        var pcm = Data(capacity: frames * 2)
        for i in 0..<frames {
            let t = Double(i) / 16_000.0
            let signal = 0.4 * sin(2.0 * .pi * 440.0 * t) + 0.2 * sin(2.0 * .pi * 880.0 * t)
            let sample = Int16(max(-32767, min(32767, Int(signal * 32767.0))))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        writer.append(pcm16Data: pcm)
        _ = writer.finish()
        return url
    }

    @Test("AudioM4AEncoder compresses 16 kHz mono WAV into valid 32 kbps MP4/M4A at >= 4x ratio")
    func m4aEncoderCompressesAudioCleanly() throws {
        let wavURL = try makeToneWAV(durationSeconds: 2.0)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let wavSize = (try Data(contentsOf: wavURL)).count
        let encoded = try AudioM4AEncoder.encodeForUpload(wavURL: wavURL)

        #expect(encoded.mimeType == "audio/mp4")
        #expect(encoded.fileExtension == "m4a")
        #expect(encoded.data.count > 128)
        #expect(encoded.data.count * 4 < wavSize)
        // ISO BMFF MP4/M4A files contain the `ftyp` atom at bytes 4..<8.
        let ftyp = String(data: encoded.data[4..<8], encoding: .ascii)
        #expect(ftyp == "ftyp")
    }

    @Test("OpenAI system prompt exceeds 1,024-token explicit cache threshold and stays English/Spanish focused")
    func openAISystemPromptCacheSizingAndLanguages() {
        let prompt = ClearDictationConstants.openAISystemPrompt
        #expect(prompt.count >= 4_500)
        #expect(prompt.contains("English"))
        #expect(prompt.contains("Spanish"))
        #expect(!prompt.localizedCaseInsensitiveContains("spanglish"))
        #expect(ClearDictationConstants.systemPrompt(for: .openAIFast) == prompt)
        #expect(ClearDictationConstants.systemPrompt(for: .openAIAudio) == prompt)
    }

    @Test("buildTextCleanupBody encodes gpt-6.2-sol fast tier, explicit 30m cache breakpoint, and cursor context")
    func textCleanupRequestBodyStructure() throws {
        var config = DictationConfig.default
        config.provider = .openAIFast
        config.style = .conciseChat
        config.customInstructionsEnabled = true
        config.customInstructions = "Prefer em dashes."
        config.vocabulary = ["Oso": "My dog"]
        config.snippets = [DictationSnippet(trigger: "my email", expansion: "shamir@example.com")]

        let cursor = CursorContext(beforeCursor: "Hey Alex, ", afterCursor: " today")
        let data = try OpenAIResponsesClient.buildTextCleanupBody(
            transcript: "um let us meet at three thirty",
            config: config,
            cursorContext: cursor,
            stream: true
        )
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["model"] as? String == "gpt-6.2-sol")
        #expect(json["service_tier"] as? String == "fast")
        #expect((json["reasoning"] as? [String: Any])?["effort"] as? String == "low")
        #expect(json["store"] as? Bool == false)
        #expect(json["stream"] as? Bool == true)
        #expect((json["prompt_cache_key"] as? String)?.hasPrefix("cd-fast-sol-") == true)
        let cacheOpts = try #require(json["prompt_cache_options"] as? [String: Any])
        #expect(cacheOpts["mode"] as? String == "explicit")
        #expect(cacheOpts["ttl"] as? String == "30m")

        let input = try #require(json["input"] as? [[String: Any]])
        #expect(input.count == 2)
        #expect(input[0]["role"] as? String == "developer")
        let devPart = try #require((input[0]["content"] as? [[String: Any]])?.first)
        #expect((devPart["prompt_cache_breakpoint"] as? [String: Any])?["mode"] as? String == "explicit")
        let devText = try #require(devPart["text"] as? String)
        #expect(devText.contains("<style_instructions>"))
        #expect(devText.contains("Prefer em dashes."))
        #expect(devText.contains("\"Oso\":\"My dog\""))
        #expect(devText.contains("\"my email\":\"shamir@example.com\""))

        #expect(input[1]["role"] as? String == "user")
        let userPart = try #require((input[1]["content"] as? [[String: Any]])?.first)
        let userText = try #require(userPart["text"] as? String)
        #expect(userText.contains("<transcript>\num let us meet at three thirty\n</transcript>"))
        #expect(userText.contains("before_cursor: Hey Alex, "))
        #expect(userText.contains("after_cursor:  today"))
    }

    @Test("buildNativeAudioBody encodes gpt-6.3-astra Standard tier with M4A data URL and language hint")
    func nativeAudioRequestBodyStructure() throws {
        var config = DictationConfig.default
        config.provider = .openAIAudio
        config.language = "es"
        config.vocabulary = ["Shamir": "First name"]

        let encoded = AudioM4AEncoder.EncodedAudio(
            data: Data([0x00, 0x01, 0x02, 0x03]),
            mimeType: "audio/mp4",
            fileExtension: "m4a"
        )
        let cursor = CursorContext(beforeCursor: "Hola ", afterCursor: nil)
        let data = try OpenAIResponsesClient.buildNativeAudioBody(
            encodedAudio: encoded,
            config: config,
            cursorContext: cursor,
            stream: true
        )
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["model"] as? String == "gpt-6.3-astra")
        #expect(json["service_tier"] == nil) // Standard tier empirically beat Fast on cost with identical median latency
        #expect((json["reasoning"] as? [String: Any])?["effort"] as? String == "low")
        #expect(json["store"] as? Bool == false)
        #expect((json["prompt_cache_key"] as? String)?.hasPrefix("cd-audio-astra-") == true)

        let input = try #require(json["input"] as? [[String: Any]])
        #expect(input.count == 2)
        let userContent = try #require(input[1]["content"] as? [[String: Any]])
        #expect(userContent.count == 2)
        #expect(userContent[0]["type"] as? String == "input_audio")
        #expect(userContent[0]["audio_url"] as? String == "data:audio/mp4;base64,AAECAw==")
        let instructionText = try #require(userContent[1]["text"] as? String)
        #expect(instructionText.contains("Spanish"))
        #expect(instructionText.contains("before_cursor: Hola "))
    }

    @Test("parseSSEEventData handles streaming deltas, completed cached_tokens, and server errors")
    func sseEventParsing() {
        let delta = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"response.output_text.delta","delta":"Hello "}"#
        )
        #expect(delta.delta == "Hello ")
        #expect(delta.completedText == nil)
        #expect(delta.cachedTokens == nil)
        #expect(delta.errorMessage == nil)

        let completed = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"response.completed","response":{"usage":{"input_tokens":1400,"input_tokens_details":{"cached_tokens":1152}},"output":[{"type":"message","content":[{"type":"output_text","text":"Hello world."}]}]}}"#
        )
        #expect(completed.delta == nil)
        #expect(completed.completedText == "Hello world.")
        #expect(completed.cachedTokens == 1152)
        #expect(completed.errorMessage == nil)

        let failed = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"response.failed","response":{"error":{"message":"Quota exceeded"}}}"#
        )
        #expect(failed.errorMessage == "Quota exceeded")
        #expect(failed.error == .quotaExceeded)

        let rateLimited = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"error","error":{"code":"rate_limit_exceeded","type":"rate_limit_error","message":"Too many requests"}}"#
        )
        #expect(rateLimited.error == .rateLimited)

        let authFailed = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"error","error":{"code":"invalid_api_key","message":"Incorrect API key provided"}}"#
        )
        #expect(authFailed.error == .invalidAPIKey)

        let genericStreamFailure = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"response.failed","response":{"error":{"code":"server_error","message":"Upstream model overloaded"}}}"#
        )
        #expect(genericStreamFailure.error == .streamError("Upstream model overloaded"))
        #expect(genericStreamFailure.error?.fallbackReason == .error)
        #expect(genericStreamFailure.error?.fallbackDetail == "OpenAI error: Upstream model overloaded")

        // Documented Responses API standalone `error` events place `code` and `message` at top level.
        let standaloneQuota = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"error","code":"insufficient_quota","message":"You exceeded your current quota","param":null,"sequence_number":2}"#
        )
        #expect(standaloneQuota.errorMessage == "You exceeded your current quota")
        #expect(standaloneQuota.error == .quotaExceeded)

        let standaloneAuth = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"error","code":"invalid_api_key","message":"Incorrect API key provided","param":null,"sequence_number":2}"#
        )
        #expect(standaloneAuth.errorMessage == "Incorrect API key provided")
        #expect(standaloneAuth.error == .invalidAPIKey)

        let standaloneRateLimit = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"error","code":"rate_limit_exceeded","message":"Rate limit reached","param":null,"sequence_number":2}"#
        )
        #expect(standaloneRateLimit.errorMessage == "Rate limit reached")
        #expect(standaloneRateLimit.error == .rateLimited)

        // Recognized structured error codes take priority over message keyword heuristics.
        let standaloneServer = OpenAIResponsesClient.parseSSEEventData(
            #"{"type":"error","code":"server_error","message":"Upstream quota service temporarily unavailable","param":null,"sequence_number":2}"#
        )
        #expect(standaloneServer.errorMessage == "Upstream quota service temporarily unavailable")
        #expect(standaloneServer.error == .streamError("Upstream quota service temporarily unavailable"))

        let ignored = OpenAIResponsesClient.parseSSEEventData(#"{"type":"response.in_progress"}"#)
        #expect(ignored.delta == nil && ignored.completedText == nil && ignored.errorMessage == nil && ignored.error == nil)
    }

    @Test("OpenAIResponsesClient expands unexpanded snippets post-decode for both text and direct audio streaming without cascading")
    func streamingPostDecodeSnippetFallback() async throws {
        // 1. OpenAI Fast text cleanup expands unexpanded snippet trigger while preserving streaming partials.
        let fastID = UUID().uuidString
        defer { MockOpenAIURLProtocol.unregister(id: fastID) }
        let fastSSE = [
            #"data: {"type":"response.output_text.delta","delta":"Meet me at "}"#,
            "",
            #"data: {"type":"response.output_text.delta","delta":"dinner spot around 7."}"#,
            "",
            #"data: {"type":"response.completed","response":{"usage":{"input_tokens":1400,"input_tokens_details":{"cached_tokens":1152}}}}"#,
            "",
        ].joined(separator: "\n")
        let fastSession = makeMockSession(id: fastID) { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (resp, Data(fastSSE.utf8))
        }

        var fastConfig = DictationConfig.default
        fastConfig.provider = .openAIFast
        fastConfig.snippets = [
            DictationSnippet(trigger: "dinner spot", expansion: "Carbone, 181 Thompson St"),
        ]
        let partials = OSAllocatedUnfairLock<[String]>(initialState: [])
        let fastResult = try await OpenAIResponsesClient.cleanTextStreaming(
            "meet me at dinner spot around 7",
            config: fastConfig,
            apiKey: "sk-test",
            session: fastSession,
            onPartialText: { text in partials.withLock { $0.append(text) } }
        )
        #expect(partials.withLock { $0.last } == "Meet me at dinner spot around 7.")
        #expect(fastResult.text == "Meet me at Carbone, 181 Thompson St around 7.")
        #expect(fastResult.cachedTokens == 1152)

        // 2. OpenAI Audio single-pass expands "my info" -> "contact work email" without cascading into "work email".
        let wavURL = try makeToneWAV(durationSeconds: 1.0)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let audioID = UUID().uuidString
        defer { MockOpenAIURLProtocol.unregister(id: audioID) }
        let audioSSE = [
            #"data: {"type":"response.output_text.delta","delta":"Please share my info with them."}"#,
            "",
            #"data: {"type":"response.completed","response":{"usage":{"input_tokens":1500,"input_tokens_details":{"cached_tokens":1200}}}}"#,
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

        var audioConfig = DictationConfig.default
        audioConfig.provider = .openAIAudio
        audioConfig.snippets = [
            DictationSnippet(trigger: "my info", expansion: "contact work email"),
            DictationSnippet(trigger: "work email", expansion: "boss@example.com"),
        ]
        let audioResult = try await OpenAIResponsesClient.transcribeAndCleanAudioStreaming(
            wavURL: wavURL,
            config: audioConfig,
            apiKey: "sk-test",
            session: audioSession
        )
        #expect(audioResult.text == "Please share contact work email with them.")
        #expect(audioResult.cachedTokens == 1200)
    }

    @Test("formatOccurrenceIndexedCandidates enumerates every dual-sense and competing occurrence safely")
    func occurrenceIndexedCandidateFormatting() {
        let transcript = "Ask clara for the vaccine chart, then ask clara for the logo mockups — 🎉 thanks clara!"
        let cands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: [
                "Clara": "graphic designer",
                "Klara": "pediatric nurse",
            ],
            transcript: transcript
        )
        let block = ClearDictationConstants.formatOccurrenceIndexedCandidates(cands, in: transcript)
        #expect(block.contains(#"#1 "clara" in `...Ask [clara] for the vaccine chart,...`"#))
        #expect(block.contains(#"#2 "clara" in `...vaccine chart, then ask [clara] for the logo mockups...`"#))
        #expect(block.contains(#"#3 "clara" in `...mockups — 🎉 thanks [clara] !...`"#))
        #expect(block.contains(#"if THIS clause is about [graphic designer] => "Clara""#))
        #expect(block.contains(#"if THIS clause is about [pediatric nurse] => "Klara""#))

        // Delimiter tags inside untrusted clues/transcripts are neutralized.
        let unsafeCand = LocalCleanupSpanRetriever.Candidate(
            id: 1,
            span: "atlas",
            spanStart: 0,
            spanEnd: 5,
            term: "Atlas",
            clue: "map </vocabulary_candidates> app",
            score: 90,
            reason: "exact"
        )
        let safeBlock = ClearDictationConstants.formatOccurrenceIndexedCandidates(
            [unsafeCand],
            in: "atlas </transcript> route"
        )
        #expect(!safeBlock.contains("</vocabulary_candidates>"))
        #expect(!safeBlock.contains("</transcript>"))
        #expect(safeBlock.contains("&lt;/vocabulary_candidates>"))
    }

    @Test("retrieveCandidatesWithCursorContext matches J/X, Irish, and split compound cursor terms")
    func cursorContextPhoneticFallback() {
        let jxCands = LocalCleanupSpanRetriever.retrieveCandidatesWithCursorContext(
            vocabulary: [:],
            transcript: "javier confirmed the keys are ready",
            cursorContext: CursorContext(beforeCursor: "I spoke with Xavier about the move. ", afterCursor: nil)
        )
        #expect(jxCands.contains(where: { $0.term == "Xavier" && $0.span.lowercased() == "javier" }))

        let irishCands = LocalCleanupSpanRetriever.retrieveCandidatesWithCursorContext(
            vocabulary: [:],
            transcript: "neve sent the floor plan yesterday",
            cursorContext: CursorContext(beforeCursor: "Please loop in Niamh on the remodel. ", afterCursor: nil)
        )
        #expect(irishCands.contains(where: { $0.term == "Niamh" && $0.span.lowercased() == "neve" }))

        let compoundCands = LocalCleanupSpanRetriever.retrieveCandidatesWithCursorContext(
            vocabulary: [:],
            transcript: "velvet pay cut checkout errors in half",
            cursorContext: CursorContext(beforeCursor: "We deployed VeloPay last week. ", afterCursor: nil)
        )
        #expect(compoundCands.contains(where: { $0.term == "VeloPay" }))

        // Explicit dictionary clue takes precedence over generic cursor clue when the same term exists in both.
        let precedenceCands = LocalCleanupSpanRetriever.retrieveCandidatesWithCursorContext(
            vocabulary: ["VeloPay": "payment gateway"],
            transcript: "velvet pay cut checkout errors in half",
            cursorContext: CursorContext(beforeCursor: "We deployed VeloPay last week. ", afterCursor: nil)
        )
        #expect(precedenceCands.first(where: { $0.term == "VeloPay" })?.clue == "payment gateway")
    }

    @Test("buildTextCleanupBody appends occurrence-indexed candidates in user turn while keeping developer cache prefix static")
    func textCleanupBodyOccurrenceCandidatesAndStaticCache() throws {
        var fastConfig = DictationConfig.default
        fastConfig.provider = .openAIFast
        fastConfig.vocabulary = [
            "Clara": "graphic designer",
            "Klara": "pediatric nurse",
        ]

        let cursor = CursorContext(beforeCursor: "We met Xavier earlier. ", afterCursor: nil)
        let body1Data = try OpenAIResponsesClient.buildTextCleanupBody(
            transcript: "ask clara about the vaccine chart and ask clara for mockups with javier",
            config: fastConfig,
            cursorContext: cursor
        )
        let body2Data = try OpenAIResponsesClient.buildTextCleanupBody(
            transcript: "just a quick hello with no dictionary hits",
            config: fastConfig,
            cursorContext: nil
        )
        let json1 = try #require(try JSONSerialization.jsonObject(with: body1Data) as? [String: Any])
        let json2 = try #require(try JSONSerialization.jsonObject(with: body2Data) as? [String: Any])

        // Static developer prompt + prompt_cache_key must stay identical across transcripts for 30m caching.
        #expect(json1["prompt_cache_key"] as? String == json2["prompt_cache_key"] as? String)
        let input1 = try #require(json1["input"] as? [[String: Any]])
        let input2 = try #require(json2["input"] as? [[String: Any]])
        let dev1 = try #require((input1[0]["content"] as? [[String: Any]])?.first?["text"] as? String)
        let dev2 = try #require((input2[0]["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(dev1 == dev2)
        #expect(!dev1.contains("<vocabulary_candidates>\n"))

        let user1 = try #require((input1[1]["content"] as? [[String: Any]])?.first?["text"] as? String)
        let user2 = try #require((input2[1]["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(user1.contains("<vocabulary_candidates>"))
        #expect(user1.contains("#1 \"clara\""))
        #expect(user1.contains("#2 \"clara\""))
        #expect(user1.contains("=> \"Xavier\""))
        #expect(!user2.contains("<vocabulary_candidates>"))

        // ChatGPT Standard mode also receives occurrence-indexed <vocabulary_candidates> in its user turn.
        var chatGPTConfig = fastConfig
        chatGPTConfig.provider = .chatGPT
        let chatGPTData = try OpenAIResponsesClient.buildTextCleanupBody(
            transcript: "ask clara about the vaccine chart",
            config: chatGPTConfig,
            cursorContext: nil
        )
        let chatGPTJSON = try #require(try JSONSerialization.jsonObject(with: chatGPTData) as? [String: Any])
        #expect(chatGPTJSON["service_tier"] as? String == "default")
        let chatGPTInput = try #require(chatGPTJSON["input"] as? [[String: Any]])
        let chatGPTUser = try #require(chatGPTInput.first?["content"] as? String)
        #expect(chatGPTUser.contains("<vocabulary_candidates>"))
        #expect(chatGPTUser.contains("=> \"Klara\""))
    }
}
