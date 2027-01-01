import Foundation
import os
import Testing
@testable import ClearDictationKit

@Suite("OpenAIResponsesClient")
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
                if response.value(forHTTPHeaderField: "X-Mock-Drop") != nil {
                    // Let the client start reading the body before the connection drops.
                    Thread.sleep(forTimeInterval: 0.1)
                    client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    return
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

    @Test("OpenAI system prompt exceeds 1,024-token explicit cache threshold and stays English/Spanish focused")
    func openAISystemPromptCacheSizingAndLanguages() {
        let prompt = ClearDictationConstants.openAISystemPrompt
        #expect(prompt.count >= 4_500)
        #expect(prompt.contains("English"))
        #expect(prompt.contains("Spanish"))
        #expect(!prompt.localizedCaseInsensitiveContains("spanglish"))
        #expect(ClearDictationConstants.systemPrompt(for: .chatGPT) == prompt)
        #expect(ClearDictationConstants.systemPrompt(for: .openAIFast) == prompt)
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

    @Test("OpenAIResponsesClient expands unexpanded snippets post-decode during text streaming without cascading")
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

        // 2. Non-cascading post-decode expansion: "my info" -> "contact work email" does not cascade into "work email".
        let cascadeID = UUID().uuidString
        defer { MockOpenAIURLProtocol.unregister(id: cascadeID) }
        let cascadeSSE = [
            #"data: {"type":"response.output_text.delta","delta":"Please share my info with them."}"#,
            "",
            #"data: {"type":"response.completed","response":{"usage":{"input_tokens":1500,"input_tokens_details":{"cached_tokens":1200}}}}"#,
            "",
        ].joined(separator: "\n")
        let cascadeSession = makeMockSession(id: cascadeID) { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (resp, Data(cascadeSSE.utf8))
        }

        var cascadeConfig = DictationConfig.default
        cascadeConfig.provider = .openAIFast
        cascadeConfig.snippets = [
            DictationSnippet(trigger: "my info", expansion: "contact work email"),
            DictationSnippet(trigger: "work email", expansion: "boss@example.com"),
        ]
        let cascadeResult = try await OpenAIResponsesClient.cleanTextStreaming(
            "please share my info with them",
            config: cascadeConfig,
            apiKey: "sk-test",
            session: cascadeSession
        )
        #expect(cascadeResult.text == "Please share contact work email with them.")
        #expect(cascadeResult.cachedTokens == 1200)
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

extension OpenAIResponsesClientTests {
    @Test("Only response.completed finishes a cleanup and carries cache usage",
          arguments: [CleanupProvider.openAIFast, .chatGPT])
    func requireCompletedEvent(_ provider: CleanupProvider) async throws {
        let id = UUID().uuidString
        let delta = #"data: {"type":"response.output_text.delta","delta":"Hello world."}"# + "\n\n"
        let done = "data: [DONE]\n\n"
        let completed = #"data: {"type":"response.completed","response":{"usage":{"input_tokens_details":{"cached_tokens":1152}},"output":[{"type":"message","content":[{"type":"output_text","text":"Hello world."}]}]}}"# + "\n\n"

        func clean(_ body: String) async throws -> OpenAIResponsesClient.ResponseResult {
            let session = makeMockSession(id: id) { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "text/event-stream"])!
                return (response, Data(body.utf8))
            }
            defer {
                session.invalidateAndCancel()
                MockOpenAIURLProtocol.unregister(id: id)
            }
            // Exercise the transport directly. The unhosted iOS package tests have no Keychain entitlement.
            return try await OpenAIResponsesClient.streamResponses(
                body: Data(), bearer: "test", plan: provider == .chatGPT, rawTranscript: "hello world",
                snippets: [:], cursorContext: nil, style: .naturalClean,
                firstTokenTimeout: .seconds(6), stallTimeout: .seconds(4), totalTimeout: .seconds(15),
                session: session, onPartialText: nil
            )
        }
        let error = OpenAIClientError.streamError(provider == .chatGPT ? "ChatGPT stream interrupted." : "OpenAI stream interrupted.")
        for body in [delta, delta + done, done, delta + done + completed] {
            await #expect(throws: error) { try await clean(body) }
        }
        for body in [delta + completed, completed + done] {
            let result = try await clean(body)
            #expect(result.text == "Hello world.")
            #expect(result.cachedTokens == 1152)
        }
    }
}

extension OpenAIResponsesClientTests {
    @Test("A connection dropped mid-stream reports offline instead of a raw URLError")
    func midStreamConnectionLoss() async {
        let id = UUID().uuidString
        defer { MockOpenAIURLProtocol.unregister(id: id) }
        let session = makeMockSession(id: id) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream", "X-Mock-Drop": "1"])!
            return (response, Data((#"data: {"type":"response.output_text.delta","delta":"Hello"}"# + "\n\n").utf8))
        }
        var config = DictationConfig.default
        config.provider = .openAIFast
        await #expect(throws: OpenAIClientError.offline) {
            try await OpenAIResponsesClient.cleanTextStreaming(
                "hello world", config: config, apiKey: "sk-test", session: session
            )
        }
    }

    @Test("Very casual keeps an expanded snippet exactly as saved, final period included")
    func veryCasualSnippetStaysExact() async throws {
        let id = UUID().uuidString
        defer { MockOpenAIURLProtocol.unregister(id: id) }
        let body = #"data: {"type":"response.output_text.delta","delta":"See you at my office"}"# + "\n\n"
            + #"data: {"type":"response.completed","response":{}}"# + "\n\n"
        let session = makeMockSession(id: id) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            return (response, Data(body.utf8))
        }
        let result = try await OpenAIResponsesClient.streamResponses(
            body: Data(), bearer: "test", plan: false, rawTranscript: "see you at my office",
            snippets: ["my office": "12 Main Street, Floor 3."], cursorContext: nil, style: .veryCasual,
            firstTokenTimeout: .seconds(6), stallTimeout: .seconds(4), totalTimeout: .seconds(15),
            session: session, onPartialText: nil
        )
        #expect(result.text == "see you at 12 Main Street, Floor 3.")
    }

    @Test("Very casual live text shows a snippet only once it can be typed exactly as saved")
    func veryCasualSnippetLiveText() async throws {
        let id = UUID().uuidString
        defer { MockOpenAIURLProtocol.unregister(id: id) }
        let body = ["Send it to", " 18 juniper", " Lane", " when", " you can."].map {
            #"data: {"type":"response.output_text.delta","delta":"\#($0)"}"# + "\n\n"
        }.joined() + #"data: {"type":"response.completed","response":{}}"# + "\n\n"
        let session = makeMockSession(id: id) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            return (response, Data(body.utf8))
        }
        let partials = OSAllocatedUnfairLock(initialState: [String]())
        let result = try await OpenAIResponsesClient.streamResponses(
            body: Data(), bearer: "test", plan: false, rawTranscript: "send it to my home address when you can",
            snippets: ["my home address": "18 Juniper Lane"], cursorContext: nil, style: .veryCasual,
            firstTokenTimeout: .seconds(6), stallTimeout: .seconds(4), totalTimeout: .seconds(15),
            session: session, onPartialText: { text in partials.withLock { $0.append(text) } }
        )
        #expect(partials.withLock { $0 } == [
            "send it to", "send it to 18 Juniper Lane when", "send it to 18 Juniper Lane when you can.",
        ])
        #expect(result.text == "send it to 18 Juniper Lane when you can")
    }

    @Test("Every cleanup mode keeps a snippet with a link exactly as saved in very casual")
    func veryCasualSnippetURLCase() async throws {
        let id = UUID().uuidString
        defer { MockOpenAIURLProtocol.unregister(id: id) }
        let body = #"data: {"type":"response.output_text.delta","delta":"Join my zoom link"}"# + "\n\n"
            + #"data: {"type":"response.completed","response":{}}"# + "\n\n"
        let session = makeMockSession(id: id) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            return (response, Data(body.utf8))
        }
        let snippets = ["my zoom link": "My Room: https://zoom.us/j/12?pwd=AbC."]
        let expected = "join My Room: https://zoom.us/j/12?pwd=AbC."
        let result = try await OpenAIResponsesClient.streamResponses(
            body: Data(), bearer: "test", plan: false, rawTranscript: "join my zoom link",
            snippets: snippets, cursorContext: nil, style: .veryCasual,
            firstTokenTimeout: .seconds(6), stallTimeout: .seconds(4), totalTimeout: .seconds(15),
            session: session, onPartialText: nil
        )
        #expect(result.text == expected)

        var config = DictationConfig.default
        config.style = .veryCasual
        config.snippets = snippets.map { DictationSnippet(trigger: $0.key, expansion: $0.value) }
        #expect(ApplePrivateCloudCleaner.postProcess(
            "Join my zoom link", rawTranscript: "join my zoom link", config: config, dictionaryCandidates: []
        ) == expected)
        #expect(LocalCleanupRuntime.normalizeOutput(
            "Join My Room: https://zoom.us/j/12?pwd=AbC.", rawTranscript: "join my zoom link", config: config
        ) == expected)
    }

    @Test("Snippet URL casing only applies to spoken snippets and prefers the longest URL")
    func snippetURLCaseScope() {
        let snippets = ["short one": "x.co/Ab", "long one": "(x.co/AB/Cd)", "unspoken": "y.co/Zz"]
        #expect(VeryCasualStyler(snippets: snippets, rawTranscript: "short one long one")
            .finish("see x.co/ab and x.co/ab/cd or y.co/zz") == "see x.co/Ab and x.co/AB/Cd or y.co/zz")
    }
}
