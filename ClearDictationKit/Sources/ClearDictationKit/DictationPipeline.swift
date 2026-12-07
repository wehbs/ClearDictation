import Foundation

public enum DictationPipelineError: LocalizedError, Equatable, Sendable {
    case missingGroqKey
    case missingCleanupKey(CleanupProvider)
    case emptyAudio
    case emptyTranscript
    case httpError(stage: String, statusCode: Int, message: String)
    case invalidResponse(stage: String)

    public var errorDescription: String? {
        switch self {
        case .missingGroqKey:
            "Missing Groq API key. Add your Groq key in Clear Dictation settings."
        case .missingCleanupKey(let provider):
            "Missing \(provider.displayName) API key. Add your key in Clear Dictation settings."
        case .emptyAudio:
            "No audio was recorded."
        case .emptyTranscript:
            "Transcription returned empty text."
        case .httpError(let stage, let statusCode, let message):
            if message.isEmpty {
                "\(stage) failed with HTTP \(statusCode)."
            } else {
                "\(stage) failed (HTTP \(statusCode)): \(message)"
            }
        case .invalidResponse(let stage):
            "Received an invalid response during \(stage)."
        }
    }
}

public struct DictationPipeline: Sendable {
    private static let groqEndpoint = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
    private static let openAIEndpoint = URL(string: "https://api.openai.com/v1/responses")!
    private static let anthropicEndpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let anthropicVersion = "2023-06-01"
    private static let openAIPromptCacheKey = "dictation-sol-fast-medium-v1"
    private static let anthropicPrimaryModel = "claude-sonnet-5-5"
    private static let anthropicFallbackModel = "claude-sonnet-5"
    private static let sttTimeoutSeconds: TimeInterval = 20
    private static let cleanupTimeoutSeconds: TimeInterval = 25
    private static let keyCheckTimeoutSeconds: TimeInterval = 10
    private static let wavHeaderSize = 44

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func transcribeAudio(
        wavURL: URL,
        config: DictationConfig,
        groqAPIKey: String
    ) async throws -> String {
        let trimmedKey = groqAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw DictationPipelineError.missingGroqKey
        }

        let wavData: Data
        do {
            wavData = try Data(contentsOf: wavURL)
        } catch {
            throw DictationPipelineError.emptyAudio
        }

        guard wavData.count > Self.wavHeaderSize else {
            throw DictationPipelineError.emptyAudio
        }

        let energy = AudioWAVWriter.analyzeEnergy(wavData: wavData)
        guard energy.hasAudibleAudio else {
            throw DictationPipelineError.emptyTranscript
        }

        let filename = wavURL.lastPathComponent.isEmpty ? "audio.wav" : wavURL.lastPathComponent
        let request = makeGroqRequest(
            wavData: wavData,
            filename: filename,
            config: config,
            apiKey: trimmedKey
        )

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data, stage: "Transcription")

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DictationPipelineError.invalidResponse(stage: "Transcription")
        }

        let filteredText = try extractFilteredTranscript(from: json, audioEnergy: energy)
        guard !filteredText.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }

        return filteredText
    }

    public func cleanupTranscript(
        _ rawTranscript: String,
        config: DictationConfig,
        apiKey: String
    ) async throws -> (text: String, cachedTokens: Int?) {
        let trimmedTranscript = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTranscript.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw DictationPipelineError.missingCleanupKey(config.provider)
        }

        switch config.provider {
        case .openAI:
            return try await cleanupWithOpenAI(trimmedTranscript, config: config, apiKey: trimmedKey)
        case .anthropic:
            return try await cleanupWithAnthropic(trimmedTranscript, config: config, apiKey: trimmedKey)
        case .gemini:
            return try await cleanupWithGemini(trimmedTranscript, config: config, apiKey: trimmedKey)
        }
    }

    public func run(
        wavURL: URL,
        config: DictationConfig,
        keys: APIKeys,
        onStage: (@Sendable (PipelineStage) -> Void)? = nil
    ) async throws -> DictationResult {
        let groqKey = keys.groq.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !groqKey.isEmpty else {
            throw DictationPipelineError.missingGroqKey
        }

        let cleanupKey = keys.cleanupKey(for: config.provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanupKey.isEmpty else {
            throw DictationPipelineError.missingCleanupKey(config.provider)
        }

        onStage?(.transcribing)
        let transcriptionStart = ContinuousClock.now
        let rawTranscript = try await transcribeAudio(wavURL: wavURL, config: config, groqAPIKey: groqKey)
        let transcriptionMs = millisecondsElapsed(since: transcriptionStart)

        onStage?(.cleaningUp)
        let cleanupStart = ContinuousClock.now
        let (cleanedText, cachedTokens) = try await cleanupTranscript(
            rawTranscript,
            config: config,
            apiKey: cleanupKey
        )
        let cleanupMs = millisecondsElapsed(since: cleanupStart)

        return DictationResult(
            rawTranscript: rawTranscript,
            cleanedText: cleanedText,
            transcriptionMs: transcriptionMs,
            cleanupMs: cleanupMs,
            cachedInputTokens: cachedTokens
        )
    }

    // MARK: - Lightweight API Key Verification

    public func verifyGroqKey(_ apiKey: String) async -> KeyCheckResult {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return KeyCheckResult(isValid: false, detail: "Missing Groq API key")
        }

        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/models")!)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.keyCheckTimeoutSeconds
        request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        return await performKeyCheck(request, providerName: "Groq")
    }

    public func verifyCleanupKey(provider: CleanupProvider, apiKey: String) async -> KeyCheckResult {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return KeyCheckResult(isValid: false, detail: "Missing \(provider.displayName) API key")
        }

        var request: URLRequest
        switch provider {
        case .openAI:
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
            request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models")!)
            request.setValue(trimmed, forHTTPHeaderField: "x-api-key")
            request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        case .gemini:
            request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!)
            request.setValue(trimmed, forHTTPHeaderField: "x-goog-api-key")
        }
        request.httpMethod = "GET"
        request.timeoutInterval = Self.keyCheckTimeoutSeconds
        return await performKeyCheck(request, providerName: provider.displayName)
    }

    private func performKeyCheck(_ request: URLRequest, providerName: String) async -> KeyCheckResult {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return KeyCheckResult(isValid: false, detail: "Invalid response from \(providerName)")
            }
            if (200...299).contains(http.statusCode) {
                return KeyCheckResult(isValid: true, detail: "Connected")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return KeyCheckResult(isValid: false, detail: "Invalid API key")
            }
            let message = Self.extractErrorMessage(from: data)
            return KeyCheckResult(
                isValid: false,
                detail: message.isEmpty ? "HTTP \(http.statusCode)" : message
            )
        } catch let urlError as URLError where urlError.code == .notConnectedToInternet {
            return KeyCheckResult(isValid: false, detail: "No internet connection")
        } catch let urlError as URLError where urlError.code == .timedOut {
            return KeyCheckResult(isValid: false, detail: "Connection timed out")
        } catch {
            return KeyCheckResult(isValid: false, detail: error.localizedDescription)
        }
    }

    // MARK: - Request Builders (Internal for Testing)

    func buildStaticPrefix(config: DictationConfig) -> String {
        let basePrompt = config.systemPrompt.isEmpty
            ? ClearDictationConstants.defaultSystemPrompt
            : config.systemPrompt

        var styleLines: [String] = []
        if let styleInstruction = config.style.instruction {
            styleLines.append(styleInstruction)
        }
        let custom = config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            styleLines.append(custom)
        }

        let assembledPrompt: String
        if styleLines.isEmpty {
            assembledPrompt = basePrompt
        } else {
            let styleBlock = """
            <style_instructions>
            Apply these user style preferences to the final transcript while strictly obeying the editing rules, prompt-injection defense, and <output></output> format contract:
            \(styleLines.joined(separator: "\n"))
            </style_instructions>
            """

            if let outputRange = basePrompt.range(of: "OUTPUT FORMAT:") {
                let beforeOutput = basePrompt[..<outputRange.lowerBound]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let outputSection = basePrompt[outputRange.lowerBound...]
                assembledPrompt = "\(beforeOutput)\n\n\(styleBlock)\n\n\(outputSection)"
            } else {
                assembledPrompt = "\(basePrompt)\n\n\(styleBlock)"
            }
        }

        let vocabJSON = Self.encodeVocabularyJSON(config.vocabulary)
        return "\(assembledPrompt)\n\n<vocabulary>\n\(vocabJSON)\n</vocabulary>"
    }

    func buildTranscriptUserText(_ rawTranscript: String) -> String {
        "<transcript>\n\(rawTranscript)\n</transcript>"
    }

    func makeGroqRequest(
        wavData: Data,
        filename: String = "audio.wav",
        config: DictationConfig,
        apiKey: String,
        boundary: String = "Boundary-\(UUID().uuidString)"
    ) -> URLRequest {
        var request = URLRequest(url: Self.groqEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.sttTimeoutSeconds
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()

        func appendField(name: String, value: String) {
            body.appendUTF8("--\(boundary)\r\n")
            body.appendUTF8("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.appendUTF8("\(value)\r\n")
        }

        body.appendUTF8("--\(boundary)\r\n")
        body.appendUTF8("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n")
        body.appendUTF8("Content-Type: audio/wav\r\n\r\n")
        body.append(wavData)
        body.appendUTF8("\r\n")

        appendField(name: "model", value: "whisper-large-v3")

        let language = config.language.trimmingCharacters(in: .whitespacesAndNewlines)
        appendField(name: "language", value: language.isEmpty ? "en" : language)
        appendField(name: "temperature", value: "0")
        appendField(name: "response_format", value: "verbose_json")

        if !config.vocabulary.isEmpty {
            let sortedTerms = config.vocabulary.keys.sorted().joined(separator: ", ")
            appendField(name: "prompt", value: "Names and spellings: \(sortedTerms).")
        }

        body.appendUTF8("--\(boundary)--\r\n")
        request.httpBody = body
        return request
    }

    func makeOpenAIRequest(
        rawTranscript: String,
        config: DictationConfig,
        apiKey: String
    ) throws -> URLRequest {
        let model = resolvedModel(for: .openAI, configured: config.model)
        let staticPrefix = buildStaticPrefix(config: config)
        let userText = buildTranscriptUserText(rawTranscript)

        var developerBlock: [String: Any] = [
            "type": "input_text",
            "text": staticPrefix,
        ]
        if config.enablePromptCache {
            developerBlock["prompt_cache_breakpoint"] = ["mode": "explicit"]
        }

        let userBlock: [String: Any] = [
            "type": "input_text",
            "text": userText,
        ]

        var payload: [String: Any] = [
            "model": model,
            "reasoning": ["effort": config.reasoningEffort.rawValue],
            "max_output_tokens": 8000,
            "store": false,
            "input": [
                [
                    "role": "developer",
                    "content": [developerBlock],
                ],
                [
                    "role": "user",
                    "content": [userBlock],
                ],
            ],
        ]

        if config.openAIServiceTier == .fast {
            payload["service_tier"] = "fast"
        }

        if config.enablePromptCache {
            payload["prompt_cache_key"] = Self.openAIPromptCacheKey
            payload["prompt_cache_options"] = [
                "mode": "explicit",
                "ttl": "30m",
            ]
        }

        var request = URLRequest(url: Self.openAIEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.cleanupTimeoutSeconds
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    func makeAnthropicRequest(
        rawTranscript: String,
        config: DictationConfig,
        modelOverride: String? = nil,
        apiKey: String
    ) throws -> URLRequest {
        let model = modelOverride ?? resolvedModel(for: .anthropic, configured: config.model)
        let staticPrefix = buildStaticPrefix(config: config)
        let userText = buildTranscriptUserText(rawTranscript)

        var systemBlock: [String: Any] = [
            "type": "text",
            "text": staticPrefix,
        ]
        if config.enablePromptCache {
            systemBlock["cache_control"] = ["type": "ephemeral"]
        }

        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 8000,
            "thinking": ["type": "adaptive"],
            "output_config": ["effort": config.reasoningEffort.rawValue],
            "stop_sequences": ["</output>"],
            "system": [systemBlock],
            "messages": [
                [
                    "role": "user",
                    "content": userText,
                ],
            ],
        ]

        var request = URLRequest(url: Self.anthropicEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.cleanupTimeoutSeconds
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    func makeGeminiRequest(
        rawTranscript: String,
        config: DictationConfig,
        apiKey: String
    ) throws -> URLRequest {
        let model = resolvedModel(for: .gemini, configured: config.model)
        let staticPrefix = buildStaticPrefix(config: config)
        let userText = buildTranscriptUserText(rawTranscript)

        let allowedPathCharacters = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:?#"))
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: allowedPathCharacters) ?? model

        var components = URLComponents()
        components.scheme = "https"
        components.host = "generativelanguage.googleapis.com"
        components.percentEncodedPath = "/v1beta/models/\(encodedModel):generateContent"

        guard let url = components.url else {
            throw DictationPipelineError.invalidResponse(stage: "Cleanup (Gemini)")
        }

        let payload: [String: Any] = [
            "systemInstruction": [
                "parts": [
                    ["text": staticPrefix],
                ],
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        ["text": userText],
                    ],
                ],
            ],
            "generationConfig": [
                "maxOutputTokens": 8000,
            ],
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.cleanupTimeoutSeconds
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    // MARK: - Provider Execution & Parsing

    private func cleanupWithOpenAI(
        _ rawTranscript: String,
        config: DictationConfig,
        apiKey: String
    ) async throws -> (text: String, cachedTokens: Int?) {
        let request = try makeOpenAIRequest(rawTranscript: rawTranscript, config: config, apiKey: apiKey)
        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data, stage: "Cleanup (OpenAI)")

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DictationPipelineError.invalidResponse(stage: "Cleanup (OpenAI)")
        }

        let rawText = extractOpenAIText(from: json)
        guard let rawText, !rawText.isEmpty else {
            throw DictationPipelineError.invalidResponse(stage: "Cleanup (OpenAI)")
        }

        let usage = json["usage"] as? [String: Any]
        let inputDetails = usage?["input_tokens_details"] as? [String: Any]
        let cachedTokens = inputDetails?["cached_tokens"] as? Int

        return (text: OutputExtractor.extract(from: rawText), cachedTokens: cachedTokens)
    }

    private func extractOpenAIText(from json: [String: Any]) -> String? {
        if let outputItems = json["output"] as? [[String: Any]] {
            // Find the last message item (skipping preceding reasoning items), then read its text content.
            let candidateMessages = outputItems.filter { ($0["type"] as? String) == "message" }
            let targetItem = candidateMessages.last ?? outputItems.last(where: { $0["content"] is [[String: Any]] })

            if let contentBlocks = targetItem?["content"] as? [[String: Any]] {
                let textParts = contentBlocks.compactMap { block -> String? in
                    if let text = block["text"] as? String {
                        return text
                    }
                    return nil
                }
                if !textParts.isEmpty {
                    return textParts.joined()
                }
            }
        }

        if let outputText = json["output_text"] as? String, !outputText.isEmpty {
            return outputText
        }

        return nil
    }

    private func cleanupWithAnthropic(
        _ rawTranscript: String,
        config: DictationConfig,
        apiKey: String
    ) async throws -> (text: String, cachedTokens: Int?) {
        let primaryModel = resolvedModel(for: .anthropic, configured: config.model)
        let canFallback = (primaryModel == Self.anthropicPrimaryModel)

        do {
            let outcome = try await executeAnthropicCall(
                rawTranscript: rawTranscript,
                config: config,
                model: primaryModel,
                apiKey: apiKey
            )
            let isTruncatedOrIncomplete = outcome.stopReason == "max_tokens"
                || outcome.stopReason == "refusal"
                || (outcome.stopReason != nil
                    && outcome.stopReason != "stop_sequence"
                    && outcome.stopReason != "end_turn")
            if canFallback && (isTruncatedOrIncomplete || outcome.extractedText.isEmpty) {
                let fallback = try await executeAnthropicCall(
                    rawTranscript: rawTranscript,
                    config: config,
                    model: Self.anthropicFallbackModel,
                    apiKey: apiKey
                )
                return (text: fallback.extractedText, cachedTokens: fallback.cachedTokens)
            }
            return (text: outcome.extractedText, cachedTokens: outcome.cachedTokens)
        } catch {
            guard canFallback else {
                throw error
            }
            let fallback = try await executeAnthropicCall(
                rawTranscript: rawTranscript,
                config: config,
                model: Self.anthropicFallbackModel,
                apiKey: apiKey
            )
            return (text: fallback.extractedText, cachedTokens: fallback.cachedTokens)
        }
    }

    private struct AnthropicCallOutcome {
        let extractedText: String
        let cachedTokens: Int?
        let stopReason: String?
    }

    private func executeAnthropicCall(
        rawTranscript: String,
        config: DictationConfig,
        model: String,
        apiKey: String
    ) async throws -> AnthropicCallOutcome {
        let request = try makeAnthropicRequest(
            rawTranscript: rawTranscript,
            config: config,
            modelOverride: model,
            apiKey: apiKey
        )
        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data, stage: "Cleanup (Anthropic)")

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let contentBlocks = json["content"] as? [[String: Any]]
        else {
            throw DictationPipelineError.invalidResponse(stage: "Cleanup (Anthropic)")
        }

        let rawText = contentBlocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined()

        guard !rawText.isEmpty else {
            throw DictationPipelineError.invalidResponse(stage: "Cleanup (Anthropic)")
        }

        let usage = json["usage"] as? [String: Any]
        let cachedTokens = usage?["cache_read_input_tokens"] as? Int
        let stopReason = json["stop_reason"] as? String

        return AnthropicCallOutcome(
            extractedText: OutputExtractor.extract(from: rawText),
            cachedTokens: cachedTokens,
            stopReason: stopReason
        )
    }

    private func cleanupWithGemini(
        _ rawTranscript: String,
        config: DictationConfig,
        apiKey: String
    ) async throws -> (text: String, cachedTokens: Int?) {
        let request = try makeGeminiRequest(rawTranscript: rawTranscript, config: config, apiKey: apiKey)
        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data, stage: "Cleanup (Gemini)")

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let firstCandidate = candidates.first,
              let content = firstCandidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]]
        else {
            throw DictationPipelineError.invalidResponse(stage: "Cleanup (Gemini)")
        }

        let rawText = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()

        guard !rawText.isEmpty else {
            throw DictationPipelineError.invalidResponse(stage: "Cleanup (Gemini)")
        }

        let usageMetadata = json["usageMetadata"] as? [String: Any]
        let cachedTokens = usageMetadata?["cachedContentTokenCount"] as? Int

        return (text: OutputExtractor.extract(from: rawText), cachedTokens: cachedTokens)
    }

    // MARK: - Whisper Hallucination Filtering

    /// Well-known YouTube/TED subtitle hallucinations Whisper emits on silent or near-silent audio.
    private static let unconditionalHallucinations: Set<String> = [
        "subtitles by the amara.org community",
        "subtitles by amara.org",
        "subtitles by the amara org community",
        "amara.org",
        "mbc 뉴스 이덕영입니다",
        "시청해주셔서 감사합니다",
        "ご視聴ありがとうございました",
    ]

    /// Phrases Whisper frequently hallucinates on quiet noise, rejected only when Whisper's own
    /// no_speech_prob is elevated or the recorded audio energy is very quiet.
    private static let lowConfidenceHallucinations: Set<String> = [
        "thank you",
        "thank you.",
        "thank you very much",
        "thank you for watching",
        "thanks for watching",
        "thank you for listening",
        "thanks for listening",
        "please subscribe",
        "like and subscribe",
        "subscribe to my channel",
        "bye",
        "bye-bye",
        "you",
    ]

    private func extractFilteredTranscript(
        from json: [String: Any],
        audioEnergy: AudioEnergyMetrics
    ) throws -> String {
        let isVeryQuietAudio = audioEnergy.maxWindowRMS < 0.012 && audioEnergy.peak < 0.04

        if let segments = json["segments"] as? [[String: Any]], !segments.isEmpty {
            var keptSegments: [String] = []
            for segment in segments {
                let rawSegmentText = (segment["text"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !rawSegmentText.isEmpty else { continue }

                let noSpeechProb = (segment["no_speech_prob"] as? Double) ?? 0
                let avgLogProb = (segment["avg_logprob"] as? Double) ?? 0

                // Drop segments Whisper itself marks as non-speech / silence.
                if noSpeechProb >= 0.6 {
                    continue
                }
                if noSpeechProb >= 0.4 && avgLogProb <= -0.8 {
                    continue
                }
                if Self.isHallucination(
                    rawSegmentText,
                    elevatedNoSpeech: noSpeechProb >= 0.25 || avgLogProb <= -0.9 || isVeryQuietAudio
                ) {
                    continue
                }

                keptSegments.append(rawSegmentText)
            }
            return keptSegments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let rawText = json["text"] as? String else {
            throw DictationPipelineError.invalidResponse(stage: "Transcription")
        }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || Self.isHallucination(trimmed, elevatedNoSpeech: isVeryQuietAudio) {
            return ""
        }
        return trimmed
    }

    private static func isHallucination(_ text: String, elevatedNoSpeech: Bool) -> Bool {
        let normalized = normalizeForHallucinationCheck(text)
        if normalized.isEmpty {
            return true
        }
        if unconditionalHallucinations.contains(normalized) {
            return true
        }
        if elevatedNoSpeech && lowConfidenceHallucinations.contains(normalized) {
            return true
        }
        return false
    }

    private static func normalizeForHallucinationCheck(_ text: String) -> String {
        let trimmed = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        return trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: - Utilities

    private func resolvedModel(for provider: CleanupProvider, configured: String) -> String {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? provider.defaultModel : trimmed
    }

    private static func encodeVocabularyJSON(_ vocabulary: [String: String]) -> String {
        guard !vocabulary.isEmpty,
              let data = try? JSONSerialization.data(
                  withJSONObject: vocabulary,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }

    private func validateHTTPResponse(_ response: URLResponse, data: Data, stage: String) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw DictationPipelineError.invalidResponse(stage: stage)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            let message = Self.extractErrorMessage(from: data)
            throw DictationPipelineError.httpError(
                stage: stage,
                statusCode: httpResponse.statusCode,
                message: message
            )
        }
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorObj = json["error"] as? [String: Any],
               let message = errorObj["message"] as? String
            {
                return message.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let errorString = json["error"] as? String {
                return errorString.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let message = json["message"] as? String {
                return message.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let body = String(data: data, encoding: .utf8) {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count > 300 {
                return String(trimmed.prefix(300))
            }
            return trimmed
        }
        return ""
    }

    private func millisecondsElapsed(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds) / 1e18
        return max(0, Int(((seconds + attoseconds) * 1000.0).rounded()))
    }
}

private extension Data {
    mutating func appendUTF8(_ string: String) {
        append(contentsOf: string.utf8)
    }
}
