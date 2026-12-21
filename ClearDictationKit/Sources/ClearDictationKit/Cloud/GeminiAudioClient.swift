import Foundation

public enum GeminiClientError: LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case invalidAPIKey
    case quotaExceeded
    case rateLimited
    case offline
    case timedOut
    case emptyResponse
    case blockedResponse(String)
    case streamError(String)
    case httpError(Int, String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            "Add your Gemini API key in Clear Dictation Settings."
        case .invalidAPIKey:
            "Google rejected your Gemini API key. Check it in Settings."
        case .quotaExceeded:
            "Gemini API quota reached. Check your Google AI Studio account."
        case .rateLimited:
            "Gemini rate limit hit — tap Retry in a moment."
        case .offline:
            "No internet connection."
        case .timedOut:
            "Gemini request timed out — tap Retry."
        case .emptyResponse:
            "Gemini returned empty text."
        case .blockedResponse(let reason):
            reason.isEmpty ? "Gemini blocked this response." : "Gemini blocked this response (\(reason))."
        case .streamError(let detail):
            detail.isEmpty ? "Gemini failed to complete the request." : "Gemini error: \(detail)"
        case .httpError(let code, let detail):
            detail.isEmpty ? "Gemini error (HTTP \(code))." : "Gemini error (\(code)): \(detail)"
        case .networkError(let detail):
            detail.isEmpty ? "Network error reaching Gemini." : detail
        }
    }

    var isConfigurationError: Bool {
        switch self {
        case .missingAPIKey, .invalidAPIKey, .quotaExceeded:
            true
        case .rateLimited, .offline, .timedOut, .emptyResponse, .blockedResponse, .streamError, .httpError, .networkError:
            false
        }
    }
}

/// Direct Google Gemini API streaming client for optional BYOK Gemini Audio mode.
/// - **Gemini Audio (`gemini-helium`, `thinkingLevel: "low"`)**: single-pass 32 kbps AAC `.m4a`
///   native audio transcription and cleanup over SSE (`:streamGenerateContent?alt=sse`).
public enum GeminiAudioClient {
    public static let nativeAudioModel = "gemini-helium"
    public static let thinkingLevel = "low"

    static let streamEndpoint = URL(
        string: "https://generativelanguage.googleapis.com/v1beta/models/\(nativeAudioModel):streamGenerateContent?alt=sse"
    )!
    static let validateModelEndpoint = URL(
        string: "https://generativelanguage.googleapis.com/v1beta/models/\(nativeAudioModel)"
    )!

    public struct ResponseResult: Sendable, Equatable {
        public let text: String
        public let cachedTokens: Int?

        public init(text: String, cachedTokens: Int?) {
            self.text = text
            self.cachedTokens = cachedTokens
        }
    }

    /// Lightweight API key verification (`GET /v1beta/models/gemini-helium`) for companion Settings.
    public static func validateAPIKey(_ rawKey: String, session: URLSession = .shared) async throws {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw GeminiClientError.missingAPIKey }

        var request = URLRequest(url: validateModelEndpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            throw mapURLError(urlError)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GeminiClientError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw GeminiClientError.networkError("Invalid response from Gemini.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw parseHTTPError(statusCode: http.statusCode, body: data)
        }
    }

    /// Builds the exact Gemini `generateContent` JSON body for single-pass native audio (`gemini-helium`, `low` thinking).
    static func buildNativeAudioBody(
        encodedAudio: AudioM4AEncoder.EncodedAudio,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) throws -> Data {
        let systemPrompt = OpenAIResponsesClient.buildDeveloperPrompt(config: config)
        let base64Audio = encodedAudio.data.base64EncodedString()

        var instructionLines: [String] = []
        switch DictationLanguage.resolved(from: config.language) {
        case .english:
            instructionLines.append("Transcribe and clean this English dictation.")
        case .spanish:
            instructionLines.append("Transcribe and clean this Spanish dictation.")
        case .auto:
            instructionLines.append(
                "Transcribe and clean this dictation, keeping every word and phrase in the exact language(s) spoken (including mixed-language code-switching) without translating."
            )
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
            "systemInstruction": [
                "parts": [
                    ["text": systemPrompt]
                ]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        [
                            "inlineData": [
                                "mimeType": encodedAudio.mimeType,
                                "data": base64Audio,
                            ]
                        ],
                        [
                            "text": instructionLines.joined(separator: "\n\n")
                        ],
                    ],
                ]
            ],
            "generationConfig": [
                "thinkingConfig": [
                    "thinkingLevel": thinkingLevel
                ]
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    /// Builds a text-only Gemini `generateContent` JSON body (used when `DictationPipeline.cleanupTranscript`
    /// is invoked directly with `.geminiAudio`).
    static func buildTextCleanupBody(
        transcript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) throws -> Data {
        let systemPrompt = OpenAIResponsesClient.buildDeveloperPrompt(config: config)
        let userPrompt = ClearDictationConstants.formatUserPrompt(
            transcript: transcript,
            cursorContext: cursorContext
        )
        let payload: [String: Any] = [
            "systemInstruction": [
                "parts": [
                    ["text": systemPrompt]
                ]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        ["text": userPrompt]
                    ],
                ]
            ],
            "generationConfig": [
                "thinkingConfig": [
                    "thinkingLevel": thinkingLevel
                ]
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    /// Compresses `wavURL` to 32 kbps AAC `.m4a` and streams single-pass native audio through `gemini-helium`.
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
            throw GeminiClientError.offline
        }
        let encoded = try AudioM4AEncoder.encodeForUpload(wavURL: wavURL)
        let body = try buildNativeAudioBody(
            encodedAudio: encoded,
            config: config,
            cursorContext: cursorContext
        )
        let extraSeconds = min(15.0, Double(encoded.data.count) / 24_000.0)
        return try await streamGenerateContent(
            body: body,
            apiKey: resolvedKey,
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

    /// Streams text-only cleanup through `gemini-helium` (used by `DictationPipeline.cleanupTranscript`).
    public static func cleanTextStreaming(
        _ rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        apiKey: String? = nil,
        session: URLSession = .shared,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) async throws -> ResponseResult {
        let resolvedKey = try resolveAPIKey(apiKey)
        guard !ApplePrivateCloudCleaner.isDefinitelyOffline else {
            throw GeminiClientError.offline
        }
        let body = try buildTextCleanupBody(
            transcript: rawTranscript,
            config: config,
            cursorContext: cursorContext
        )
        let extraSeconds = min(8.0, Double(rawTranscript.count) / 400.0)
        return try await streamGenerateContent(
            body: body,
            apiKey: resolvedKey,
            rawTranscriptForNormalization: rawTranscript,
            rawTranscriptForSnippets: rawTranscript,
            snippets: config.effectiveSnippets,
            cursorContext: cursorContext,
            style: config.style,
            firstTokenTimeout: .seconds(8.0 + min(4.0, extraSeconds / 2.0)),
            stallTimeout: .seconds(4.0),
            totalTimeout: .seconds(18.0 + extraSeconds),
            session: session,
            onPartialText: onPartialText
        )
    }

    // MARK: - SSE Streaming Engine

    struct SSEEvent: Sendable, Equatable {
        let delta: String?
        let cachedTokens: Int?
        let blockReason: String?
        let error: GeminiClientError?

        static let empty = SSEEvent(delta: nil, cachedTokens: nil, blockReason: nil, error: nil)
    }

    private static let blockingFinishReasons: Set<String> = [
        "SAFETY",
        "RECITATION",
        "PROHIBITED_CONTENT",
        "BLOCKLIST",
        "SPII",
    ]

    static func parseSSEEventData(_ dataString: String) -> SSEEvent {
        guard let jsonData = dataString.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return .empty
        }

        if let err = event["error"] as? [String: Any] {
            let parsed = classifyErrorObject(err, fallbackHTTPStatus: nil)
            return SSEEvent(delta: nil, cachedTokens: nil, blockReason: nil, error: parsed)
        }

        var cachedTokens: Int?
        if let usage = event["usageMetadata"] as? [String: Any],
           let cached = usage["cachedContentTokenCount"] as? Int,
           cached > 0 {
            cachedTokens = cached
        }

        var blockReason: String?
        if let feedback = event["promptFeedback"] as? [String: Any],
           let reason = feedback["blockReason"] as? String,
           !reason.isEmpty {
            blockReason = reason
        }

        var textDelta = ""
        if let candidates = event["candidates"] as? [[String: Any]],
           let first = candidates.first {
            if let finish = first["finishReason"] as? String,
               blockingFinishReasons.contains(finish) {
                blockReason = finish
            }
            if let content = first["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                for part in parts {
                    if (part["thought"] as? Bool) == true {
                        continue
                    }
                    if let text = part["text"] as? String, !text.isEmpty {
                        textDelta += text
                    }
                }
            }
        }

        return SSEEvent(
            delta: textDelta.isEmpty ? nil : textDelta,
            cachedTokens: cachedTokens,
            blockReason: blockReason,
            error: nil
        )
    }

    private static func streamGenerateContent(
        body: Data,
        apiKey: String,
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
        var mutableRequest = URLRequest(url: streamEndpoint)
        mutableRequest.httpMethod = "POST"
        mutableRequest.httpBody = body
        mutableRequest.timeoutInterval = 45
        mutableRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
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
            timeoutError: { _ in GeminiClientError.timedOut }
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
                throw GeminiClientError.networkError(error.localizedDescription)
            }

            guard let http = response as? HTTPURLResponse else {
                throw GeminiClientError.networkError("Invalid response from Gemini.")
            }

            guard (200..<300).contains(http.statusCode) else {
                var errorData = Data()
                for try await byte in bytes {
                    errorData.append(byte)
                    if errorData.count >= 4096 { break }
                }
                throw parseHTTPError(statusCode: http.statusCode, body: errorData)
            }

            var accumulated = ""
            var cachedTokens: Int?
            var blockReason: String?
            var lastEmittedPrefix = ""

            for try await rawLine in bytes.lines {
                try Task.checkCancellation()
                guard !progress.isFinished else { break }
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let payloadStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payloadStr.isEmpty || payloadStr == "[DONE]" { continue }

                let parsed = parseSSEEventData(payloadStr)
                if let sseError = parsed.error {
                    throw sseError
                }
                if let cached = parsed.cachedTokens {
                    cachedTokens = cached
                }
                if let blocked = parsed.blockReason {
                    blockReason = blocked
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
            }

            if accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let blockReason {
                throw GeminiClientError.blockedResponse(blockReason)
            }

            let normalized = ClearDictationConstants.normalizeAppleCleanupOutput(
                accumulated,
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
        let candidate = explicit ?? SharedKeychain.shared.loadGeminiAPIKey() ?? ""
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GeminiClientError.missingAPIKey
        }
        return trimmed
    }

    private static func mapURLError(_ error: URLError) -> GeminiClientError {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return .offline
        case .timedOut:
            return .timedOut
        default:
            return .networkError(error.localizedDescription)
        }
    }

    static func parseHTTPError(statusCode: Int, body: Data) -> GeminiClientError {
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let err = json["error"] as? [String: Any] {
            return classifyErrorObject(err, fallbackHTTPStatus: statusCode)
        }
        if let array = try? JSONSerialization.jsonObject(with: body) as? [[String: Any]],
           let first = array.first,
           let err = first["error"] as? [String: Any] {
            return classifyErrorObject(err, fallbackHTTPStatus: statusCode)
        }
        return classifyAPIError(
            statusCode: statusCode,
            rpcStatus: "",
            reason: "",
            message: ""
        )
    }

    private static func classifyErrorObject(
        _ err: [String: Any],
        fallbackHTTPStatus: Int?
    ) -> GeminiClientError {
        let code = (err["code"] as? Int) ?? fallbackHTTPStatus
        let status = (err["status"] as? String) ?? ""
        let message = (err["message"] as? String) ?? ""
        var reason = ""
        if let details = err["details"] as? [[String: Any]] {
            for detail in details {
                if let candidate = detail["reason"] as? String, !candidate.isEmpty {
                    reason = candidate
                    break
                }
            }
        }
        return classifyAPIError(statusCode: code, rpcStatus: status, reason: reason, message: message)
    }

    private static func classifyAPIError(
        statusCode: Int?,
        rpcStatus: String,
        reason: String,
        message: String
    ) -> GeminiClientError {
        let upperStatus = rpcStatus.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let upperReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerMessage = trimmed.lowercased()
        let sanitized = trimmed.count > 160 ? String(trimmed.prefix(160)) + "…" : trimmed

        // 1. Structured Google RPC ErrorInfo reasons take priority.
        switch upperReason {
        case "API_KEY_INVALID", "API_KEY_EXPIRED", "API_KEY_SERVICE_BLOCKED", "API_KEY_HTTP_REFERRER_BLOCKED":
            return .invalidAPIKey
        case "QUOTA_EXCEEDED", "BILLING_DISABLED":
            return .quotaExceeded
        case "RATE_LIMIT_EXCEEDED":
            return .rateLimited
        default:
            break
        }

        // 2. Key validity checks (Google often returns HTTP 400 INVALID_ARGUMENT for invalid keys).
        if upperStatus == "UNAUTHENTICATED"
            || statusCode == 401
            || lowerMessage.contains("api key not valid")
            || lowerMessage.contains("invalid api key")
            || lowerMessage.contains("api_key_invalid")
            || (statusCode == 403 && lowerMessage.contains("api key"))
        {
            return .invalidAPIKey
        }

        // 3. Quota vs transient rate limit on 429 / RESOURCE_EXHAUSTED.
        if upperStatus == "RESOURCE_EXHAUSTED" || statusCode == 429 {
            if lowerMessage.contains("quota")
                || lowerMessage.contains("billing")
                || lowerMessage.contains("per day")
                || lowerMessage.contains("daily")
                || lowerMessage.contains("limit: 0")
            {
                return .quotaExceeded
            }
            return .rateLimited
        }

        if let statusCode {
            return .httpError(statusCode, sanitized)
        }
        return .streamError(sanitized)
    }
}
