import CryptoKit
import Foundation
import os

public enum OpenAIClientError: LocalizedError, Equatable, Sendable {
    case chatGPT(ChatGPTIssue)
    case missingAPIKey
    case invalidAPIKey
    case quotaExceeded
    case rateLimited
    case offline
    case timedOut
    case emptyResponse
    case streamError(String)
    case httpError(Int, String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .chatGPT(let issue): issue.message
        case .missingAPIKey:
            "Add your OpenAI API key in Clear Dictation Settings."
        case .invalidAPIKey:
            "OpenAI rejected your API key. Check it in Settings."
        case .quotaExceeded:
            "OpenAI API quota reached. Check your OpenAI account."
        case .rateLimited:
            "OpenAI rate limit hit — tap Retry in a moment."
        case .offline:
            "No internet connection."
        case .timedOut:
            "OpenAI request timed out — tap Retry."
        case .emptyResponse:
            "OpenAI returned empty text."
        case .streamError(let detail):
            detail.isEmpty ? "OpenAI failed to complete the request." : "OpenAI error: \(detail)"
        case .httpError(let code, let detail):
            detail.isEmpty ? "OpenAI error (HTTP \(code))." : "OpenAI error (\(code)): \(detail)"
        case .networkError(let detail):
            detail.isEmpty ? "Network error reaching OpenAI." : detail
        }
    }

    var isConfigurationError: Bool {
        switch self {
        case .chatGPT, .missingAPIKey, .invalidAPIKey, .quotaExceeded:
            true
        case .rateLimited, .offline, .timedOut, .emptyResponse, .streamError, .httpError, .networkError:
            false
        }
    }

    var fallbackReason: CleanupFallbackReason {
        switch self {
        case .offline: .offline
        case .quotaExceeded, .rateLimited: .quotaLimitReached
        case .timedOut: .timeout
        case .emptyResponse: .emptyResponse
        case .chatGPT, .missingAPIKey, .invalidAPIKey: .unavailable
        case .streamError, .httpError, .networkError: .error
        }
    }

    var fallbackDetail: String {
        switch self {
        case .chatGPT(let issue): issue.message
        case .missingAPIKey:
            "OpenAI API key not set."
        case .invalidAPIKey:
            "OpenAI rejected your API key."
        case .quotaExceeded:
            "OpenAI API quota reached."
        case .rateLimited:
            "OpenAI rate limit reached."
        case .offline:
            "No internet connection."
        case .timedOut:
            "OpenAI request timed out."
        case .emptyResponse:
            "OpenAI returned empty text."
        case .streamError(let detail):
            detail.isEmpty ? "OpenAI failed to complete the request." : "OpenAI error: \(detail)"
        case .httpError(let code, let detail):
            detail.isEmpty ? "OpenAI error (HTTP \(code))." : "OpenAI error (\(code)): \(detail)"
        case .networkError(let detail):
            detail.isEmpty ? "Network error reaching OpenAI." : detail
        }
    }
}

/// Direct Responses API client. ChatGPT plan credentials never use the BYOK resolver.
/// - **ChatGPT**: GPT-6.2 Sol Standard with on-device speech recognition.
/// - **OpenAI Fast (`gpt-6.2-sol`, `fast` tier, `effort: low`)**: streaming text cleanup after on-device STT.
/// - **OpenAI Audio (`gpt-6.3-astra`, Standard tier, `effort: low`)**: single-pass 32 kbps M4A native audio.
///
/// API-key modes use explicit developer-block prompt caching (`>= 1,024` tokens, `ttl: 30m`) and `store: false`.
public enum OpenAIResponsesClient {
    public static let fastCleanupModel = "gpt-6.2-sol"
    public static let nativeAudioModel = "gpt-6.3-astra"
    static let responsesEndpoint = URL(string: "https://api.openai.com/v1/responses")!
    static let validateModelEndpoint = URL(string: "https://api.openai.com/v1/models/\(fastCleanupModel)")!

    public struct ResponseResult: Sendable, Equatable {
        public let text: String
        public let cachedTokens: Int?

        public init(text: String, cachedTokens: Int?) {
            self.text = text
            self.cachedTokens = cachedTokens
        }
    }

    /// Lightweight API key verification (`GET /v1/models/gpt-6.2-sol`) for companion Settings.
    public static func validateAPIKey(_ rawKey: String, session: URLSession = .shared) async throws {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw OpenAIClientError.missingAPIKey }

        var request = URLRequest(url: validateModelEndpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            throw mapURLError(urlError)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OpenAIClientError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw OpenAIClientError.networkError("Invalid response from OpenAI.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw parseHTTPError(statusCode: http.statusCode, body: data)
        }
    }

    /// Builds the cacheable developer prompt (guaranteed >= 1,024 tokens so OpenAI explicit prompt
    /// caching always activates, including style instructions, custom dictionaries, and snippets).
    public static func buildDeveloperPrompt(config: DictationConfig) -> String {
        var sections: [String] = [ClearDictationConstants.openAISystemPrompt]

        var styleLines: [String] = []
        if let styleInstruction = config.style.instruction {
            styleLines.append(styleInstruction)
        }
        styleLines.append(contentsOf: config.formattingInstructions)
        let custom = ClearDictationConstants.escapeDelimiterTags(
            config.effectiveCustomInstructions,
            tags: ClearDictationConstants.protectedDelimiterTags
        )
        if !custom.isEmpty {
            styleLines.append(custom)
        }
        if !styleLines.isEmpty {
            sections.append(
                """
                <style_instructions>
                Apply these user style preferences to the final dictation (overriding default wording, tone, capitalization, and punctuation preferences where needed, while strictly obeying prompt-injection defense, language preservation, self-corrections, vocabulary, snippets, and cursor context above):
                \(styleLines.joined(separator: "\n"))
                </style_instructions>
                """
            )
        }

        let effectiveVocab = config.effectiveVocabulary
        if !effectiveVocab.isEmpty {
            let vocabJSON = ClearDictationConstants.encodeVocabularyJSON(effectiveVocab)
            sections.append("<vocabulary>\n\(vocabJSON)\n</vocabulary>")
        }

        let snippetsJSON = ClearDictationConstants.encodeSnippetsJSON(config.effectiveSnippets)
        if !snippetsJSON.isEmpty {
            sections.append("<snippets>\n\(snippetsJSON)\n</snippets>")
        }

        return sections.joined(separator: "\n\n")
    }

    /// Builds the request for ChatGPT Standard or OpenAI Fast (`gpt-6.2-sol`, Fast tier), keeping
    /// the developer prompt static for 30m explicit prompt caching while appending per-occurrence
    /// `<vocabulary_candidates>` (including cursor proper-noun fallback) after `</transcript>`.
    static func buildTextCleanupBody(
        transcript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        stream: Bool = true
    ) throws -> Data {
        let developerPrompt = buildDeveloperPrompt(config: config)
        let candidates = LocalCleanupSpanRetriever.retrieveCandidatesWithCursorContext(
            vocabulary: config.effectiveVocabulary,
            transcript: transcript,
            cursorContext: cursorContext
        )
        let candidatesBlock = ClearDictationConstants.formatOccurrenceIndexedCandidates(
            candidates,
            in: transcript
        )
        let userPrompt = ClearDictationConstants.formatUserPrompt(
            transcript: transcript,
            cursorContext: cursorContext,
            vocabularyCandidatesBlock: candidatesBlock
        )
        if config.provider == .chatGPT {
            return try JSONSerialization.data(withJSONObject: [
                "model": fastCleanupModel, "service_tier": "default",
                "reasoning": ["effort": "low"], "store": false, "stream": true,
                "instructions": developerPrompt,
                "input": [["role": "user", "content": userPrompt]]
            ] as [String: Any])
        }
        let payload: [String: Any] = [
            "model": fastCleanupModel,
            "service_tier": "fast",
            "reasoning": ["effort": "low"],
            "store": false,
            "stream": stream,
            "prompt_cache_key": cacheKey(prefix: "cd-fast-sol", developerPrompt: developerPrompt),
            "prompt_cache_options": ["mode": "explicit", "ttl": "30m"],
            "input": [
                [
                    "role": "developer",
                    "content": [
                        [
                            "type": "input_text",
                            "text": developerPrompt,
                            "prompt_cache_breakpoint": ["mode": "explicit"],
                        ]
                    ],
                ],
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": userPrompt,
                        ]
                    ],
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    /// Builds the exact Responses API JSON body for OpenAI Audio (`gpt-6.3-astra`, Standard tier, M4A/WAV).
    static func buildNativeAudioBody(
        encodedAudio: AudioM4AEncoder.EncodedAudio,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        stream: Bool = true
    ) throws -> Data {
        let developerPrompt = buildDeveloperPrompt(config: config)
        let base64Audio = encodedAudio.data.base64EncodedString()

        var instructionLines: [String] = []
        switch DictationLanguage.resolved(from: config.language) {
        case .english:
            instructionLines.append("Transcribe and clean this English dictation.")
        case .spanish:
            instructionLines.append("Transcribe and clean this Spanish dictation.")
        case .auto:
            instructionLines.append("Transcribe and clean this dictation, keeping every word and phrase in the exact language(s) spoken (including mixed-language code-switching) without translating.")
        }
        if let cursorContext {
            var contextLines: [String] = []
            if !cursorContext.beforeCursor.isEmpty {
                let escapedBefore = ClearDictationConstants.escapeDelimiterTags(
                    cursorContext.beforeCursor,
                    tags: ClearDictationConstants.protectedDelimiterTags
                )
                contextLines.append("before_cursor: \(escapedBefore)")
            }
            if !cursorContext.afterCursor.isEmpty {
                let escapedAfter = ClearDictationConstants.escapeDelimiterTags(
                    cursorContext.afterCursor,
                    tags: ClearDictationConstants.protectedDelimiterTags
                )
                contextLines.append("after_cursor: \(escapedAfter)")
            }
            if !contextLines.isEmpty {
                instructionLines.append("<surrounding_text>\n\(contextLines.joined(separator: "\n"))\n</surrounding_text>")
            }
        }

        let payload: [String: Any] = [
            "model": nativeAudioModel,
            "reasoning": ["effort": "low"],
            "store": false,
            "stream": stream,
            "prompt_cache_key": cacheKey(prefix: "cd-audio-astra", developerPrompt: developerPrompt),
            "prompt_cache_options": ["mode": "explicit", "ttl": "30m"],
            "input": [
                [
                    "role": "developer",
                    "content": [
                        [
                            "type": "input_text",
                            "text": developerPrompt,
                            "prompt_cache_breakpoint": ["mode": "explicit"],
                        ]
                    ],
                ],
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_audio",
                            "audio_url": "data:\(encodedAudio.mimeType);base64,\(base64Audio)",
                        ],
                        [
                            "type": "input_text",
                            "text": instructionLines.joined(separator: "\n\n"),
                        ],
                    ],
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    /// Streams Standard or Fast text cleanup through `gpt-6.2-sol`.
    public static func cleanTextStreaming(
        _ rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        apiKey: String? = nil,
        session: URLSession = .shared,
        chatGPTStore: ChatGPTSessionStore = .shared,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) async throws -> ResponseResult {
        let plan = config.provider == .chatGPT
        let resolvedKey: String
        if plan {
            guard !ApplePrivateCloudCleaner.isDefinitelyOffline else { throw OpenAIClientError.offline }
            resolvedKey = try await chatGPTStore.accessToken()
        } else {
            resolvedKey = try resolveAPIKey(apiKey)
        }
        guard !ApplePrivateCloudCleaner.isDefinitelyOffline else {
            throw OpenAIClientError.offline
        }
        let body = try buildTextCleanupBody(
            transcript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            stream: true
        )
        let extraSeconds = min(8.0, Double(rawTranscript.count) / 400.0)
        let snippets = config.effectiveSnippets
        func runStream(bearer: String) async throws -> ResponseResult {
            try await streamResponses(
                body: body,
                bearer: bearer, plan: plan,
                rawTranscriptForNormalization: rawTranscript,
                rawTranscriptForSnippets: rawTranscript,
                snippets: snippets,
                cursorContext: cursorContext,
                style: config.style,
                firstTokenTimeout: .seconds(6.0 + min(3.0, extraSeconds / 2.0)),
                stallTimeout: .seconds(4.0),
                totalTimeout: .seconds(15.0 + extraSeconds),
                session: session,
                onPartialText: onPartialText
            )
        }
        do {
            return try await runStream(bearer: resolvedKey)
        } catch OpenAIClientError.chatGPT(.signIn) where plan {
            // If an access token was rejected early (e.g. clock skew), rotate once before pausing.
            let refreshedKey = try await chatGPTStore.refreshAccessToken(replacing: resolvedKey)
            do {
                return try await runStream(bearer: refreshedKey)
            } catch OpenAIClientError.chatGPT(let issue) {
                try? chatGPTStore.pause(issue, for: refreshedKey)
                throw OpenAIClientError.chatGPT(issue)
            }
        } catch OpenAIClientError.chatGPT(let issue) {
            try? chatGPTStore.pause(issue, for: resolvedKey)
            throw OpenAIClientError.chatGPT(issue)
        }
    }

    /// Compresses `wavURL` to 32 kbps AAC `.m4a` and streams single-pass native audio through `gpt-6.3-astra`.
    public static func transcribeAndCleanAudioStreaming(
        wavURL: URL,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        apiKey: String? = nil,
        session: URLSession = .shared,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) async throws -> ResponseResult {
        let resolvedKey = try resolveAPIKey(apiKey)
        guard !ApplePrivateCloudCleaner.isDefinitelyOffline else {
            throw OpenAIClientError.offline
        }
        let encoded = try AudioM4AEncoder.encodeForUpload(wavURL: wavURL)
        let body = try buildNativeAudioBody(
            encodedAudio: encoded,
            config: config,
            cursorContext: cursorContext,
            stream: true
        )
        let extraSeconds = min(15.0, Double(encoded.data.count) / 24_000.0)
        return try await streamResponses(
            body: body,
            bearer: resolvedKey, plan: false,
            rawTranscriptForNormalization: "",
            rawTranscriptForSnippets: nil,
            snippets: config.effectiveSnippets,
            cursorContext: cursorContext,
            style: config.style,
            firstTokenTimeout: .seconds(12.0 + min(6.0, extraSeconds / 2.0)),
            stallTimeout: .seconds(5.0),
            totalTimeout: .seconds(25.0 + extraSeconds),
            session: session,
            onPartialText: onPartialText
        )
    }

    // MARK: - SSE Streaming Engine

    struct SSEEvent: Sendable, Equatable {
        let delta: String?
        let completedText: String?
        let cachedTokens: Int?
        let errorMessage: String?
        let error: OpenAIClientError?
        var completed = false

        static let empty = SSEEvent(
            delta: nil,
            completedText: nil,
            cachedTokens: nil,
            errorMessage: nil,
            error: nil
        )
    }

    static func parseSSEEventData(_ dataString: String, plan: Bool = false) -> SSEEvent {
        guard let jsonData = dataString.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let type = event["type"] as? String else {
            return .empty
        }

        switch type {
        case "response.output_text.delta":
            return SSEEvent(
                delta: event["delta"] as? String,
                completedText: nil,
                cachedTokens: nil,
                errorMessage: nil,
                error: nil
            )

        case "response.completed":
            var text = ""
            var cachedTokens: Int?
            if let resp = event["response"] as? [String: Any] {
                if let usage = resp["usage"] as? [String: Any],
                   let details = usage["input_tokens_details"] as? [String: Any],
                   let cached = details["cached_tokens"] as? Int {
                    cachedTokens = cached
                }
                if let output = resp["output"] as? [[String: Any]] {
                    for item in output where (item["type"] as? String) == "message" {
                        if let content = item["content"] as? [[String: Any]] {
                            for part in content where (part["type"] as? String) == "output_text" {
                                if let t = part["text"] as? String {
                                    text += t
                                }
                            }
                        }
                    }
                }
            }
            return SSEEvent(
                delta: nil,
                completedText: text.isEmpty ? nil : text,
                cachedTokens: cachedTokens,
                errorMessage: nil,
                error: nil,
                completed: true
            )

        case "error", "response.failed", "response.incomplete":
            if plan {
                return SSEEvent(delta: nil, completedText: nil, cachedTokens: nil, errorMessage: nil,
                                error: planError(status: nil, body: jsonData))
            }
            let nestedError: [String: Any]? =
                (event["error"] as? [String: Any])
                ?? ((event["response"] as? [String: Any])?["error"] as? [String: Any])
            let message = ((nestedError?["message"] as? String) ?? (event["message"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let code = ((nestedError?["code"] as? String) ?? (event["code"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Read `type` only from a nested error object; top-level `event["type"]` is the SSE event name.
            let errorType = ((nestedError?["type"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayMessage = message.isEmpty ? "OpenAI failed to complete the request." : message
            let classified = classifyAPIError(
                statusCode: nil,
                code: code,
                type: errorType,
                message: message
            )
            return SSEEvent(
                delta: nil,
                completedText: nil,
                cachedTokens: nil,
                errorMessage: displayMessage,
                error: classified
            )

        default:
            return .empty
        }
    }

    private static func streamResponses(
        body: Data,
        bearer: String,
        plan: Bool,
        rawTranscriptForNormalization: String,
        rawTranscriptForSnippets: String?,
        snippets: [String: String],
        cursorContext: CursorContext?,
        style: DictationStyle,
        firstTokenTimeout: Duration,
        stallTimeout: Duration,
        totalTimeout: Duration,
        session: URLSession,
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> ResponseResult {
        var mutableRequest = URLRequest(url: responsesEndpoint)
        mutableRequest.httpMethod = "POST"
        mutableRequest.httpBody = body
        mutableRequest.timeoutInterval = 45
        mutableRequest.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        mutableRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        mutableRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let request = mutableRequest

        let policy = CleanupStreamTimeoutPolicy(
            firstToken: firstTokenTimeout,
            interChunkStall: stallTimeout,
            totalCeiling: totalTimeout
        )
        return try await CleanupTimeoutRace.run(
            policy: policy,
            timeoutError: { _ in OpenAIClientError.timedOut }
        ) { progress in
            let bytes: URLSession.AsyncBytes
            let response: URLResponse
            do {
                (bytes, response) = try await session.bytes(for: request)
            } catch let urlError as URLError {
                throw mapURLError(urlError)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw OpenAIClientError.networkError(error.localizedDescription)
            }

            guard let http = response as? HTTPURLResponse else {
                throw OpenAIClientError.networkError("Invalid response from OpenAI.")
            }

            guard (200..<300).contains(http.statusCode) else {
                var errorData = Data()
                for try await byte in bytes {
                    errorData.append(byte)
                    if errorData.count >= 4096 { break }
                }
                if plan { throw planError(status: http.statusCode, body: errorData) }
                throw parseHTTPError(statusCode: http.statusCode, body: errorData)
            }

            var accumulated = ""
            var completedFallbackText: String?
            var cachedTokens: Int?
            var lastEmittedPrefix = ""
            var didComplete = false

            for try await rawLine in bytes.lines {
                try Task.checkCancellation()
                guard !progress.isFinished else { break }
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let payloadStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payloadStr.isEmpty || payloadStr == "[DONE]" { continue }

                let parsed = parseSSEEventData(payloadStr, plan: plan)
                if let sseError = parsed.error {
                    throw sseError
                }
                if let delta = parsed.delta, !delta.isEmpty {
                    accumulated += delta
                    progress.noteProgress()
                    if let onPartialText,
                       !progress.isFinished,
                       let safePrefix = ApplePrivateCloudCleaner.streamingStablePrefix(
                           from: accumulated,
                           rawTranscript: rawTranscriptForNormalization,
                           cursorContext: cursorContext
                       ) {
                        let styledPrefix = style == .veryCasual ? safePrefix.lowercased() : safePrefix
                        if styledPrefix.count > lastEmittedPrefix.count,
                           styledPrefix.hasPrefix(lastEmittedPrefix) {
                            lastEmittedPrefix = styledPrefix
                            onPartialText(styledPrefix)
                        }
                    }
                }
                if let completed = parsed.completedText {
                    completedFallbackText = completed
                }
                if let cached = parsed.cachedTokens {
                    cachedTokens = cached
                }
                if parsed.completed { didComplete = true; break }
            }

            if plan && !didComplete { throw OpenAIClientError.streamError("ChatGPT stream interrupted.") }
            let rawFinal = accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (completedFallbackText ?? "")
                : accumulated
            let normalized = ClearDictationConstants.normalizeAppleCleanupOutput(
                rawFinal,
                rawTranscript: rawTranscriptForNormalization,
                cursorContext: cursorContext,
                style: style
            )
            let expanded = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
                in: normalized,
                snippets: snippets,
                rawTranscript: rawTranscriptForSnippets
            )
            let finalText = style == .veryCasual ? expanded.lowercased() : expanded
            return ResponseResult(text: finalText, cachedTokens: cachedTokens)
        }
    }

    private static func resolveAPIKey(_ explicit: String?) throws -> String {
        let candidate = explicit ?? SharedKeychain.shared.loadOpenAIAPIKey() ?? ""
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OpenAIClientError.missingAPIKey
        }
        return trimmed
    }

    private static func cacheKey(prefix: String, developerPrompt: String) -> String {
        let digest = SHA256.hash(data: Data(developerPrompt.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(hex)"
    }

    private static func mapURLError(_ error: URLError) -> OpenAIClientError {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return .offline
        case .timedOut:
            return .timedOut
        default:
            return .networkError(error.localizedDescription)
        }
    }

    static func planError(status: Int?, body: Data) -> OpenAIClientError {
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let response = json?["response"] as? [String: Any]
        let detail = json?["error"] as? [String: Any] ?? response?["error"] as? [String: Any]
        let code = detail?["code"] as? String ?? json?["code"] as? String
        switch code {
        case "subscription_sharing_usage_limit_exceeded", "insufficient_quota": return .chatGPT(.usageLimit)
        case "subscription_sharing_invalid_user", "authentication_error", "invalid_token": return .chatGPT(.signIn)
        case "subscription_sharing_unsupported_capability", "subscription_sharing_user_not_eligible",
             "subscription_sharing_route_not_supported", "chatpass_v2_scope_not_authorized",
             "chatpass_v2_invalid_authorization_context", "model_not_found": return .chatGPT(.unavailable)
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
            return .networkError("ChatGPT is temporarily unavailable.")
        case "rate_limit_exceeded": return .rateLimited
        default: break
        }
        switch status {
        case 401: return .chatGPT(.signIn)
        case 400, 403, 404: return .chatGPT(.unavailable)
        case 429: return .chatGPT(.usageLimit)
        default: return .networkError("ChatGPT couldn’t complete cleanup.")
        }
    }

    private static func parseHTTPError(statusCode: Int, body: Data) -> OpenAIClientError {
        var message = ""
        var code = ""
        var type = ""
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let err = json["error"] as? [String: Any] {
            message = (err["message"] as? String) ?? ""
            code = (err["code"] as? String) ?? ""
            type = (err["type"] as? String) ?? ""
        }
        return classifyAPIError(statusCode: statusCode, code: code, type: type, message: message)
    }

    private static func classifyAPIError(
        statusCode: Int?,
        code: String,
        type: String,
        message: String
    ) -> OpenAIClientError {
        let lowerCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerType = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerMessage = trimmed.lowercased()
        let sanitized = trimmed.count > 160 ? String(trimmed.prefix(160)) + "…" : trimmed

        // 1. Prioritize explicit structured API error codes/types over free-text message heuristics.
        if !lowerCode.isEmpty {
            switch lowerCode {
            case "invalid_api_key", "incorrect_api_key", "authentication_error":
                return .invalidAPIKey
            case "insufficient_quota", "billing_hard_limit_reached", "quota_exceeded":
                return .quotaExceeded
            case "rate_limit_exceeded", "too_many_requests":
                return .rateLimited
            case "server_error", "internal_error", "model_error", "invalid_request_error":
                if let statusCode {
                    return .httpError(statusCode, sanitized)
                }
                return .streamError(sanitized)
            default:
                break
            }
        }

        if !lowerType.isEmpty {
            switch lowerType {
            case "authentication_error":
                return .invalidAPIKey
            case "insufficient_quota":
                return .quotaExceeded
            case "rate_limit_error":
                if lowerMessage.contains("quota") || lowerMessage.contains("billing") {
                    return .quotaExceeded
                }
                return .rateLimited
            default:
                break
            }
        }

        // 2. Fall back to HTTP status code and message heuristics when no recognized structured code exists.
        if statusCode == 401
            || lowerMessage.contains("invalid api key")
            || lowerMessage.contains("incorrect api key")
        {
            return .invalidAPIKey
        }
        if (statusCode == nil || statusCode == 429)
            && (lowerMessage.contains("insufficient_quota")
                || lowerMessage.contains("quota")
                || lowerMessage.contains("billing"))
        {
            return .quotaExceeded
        }
        if statusCode == 429
            || (statusCode == nil && lowerMessage.contains("rate limit"))
        {
            return .rateLimited
        }

        if let statusCode {
            return .httpError(statusCode, sanitized)
        }
        return .streamError(sanitized)
    }
}
