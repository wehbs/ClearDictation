import Foundation

public enum DictationPipelineError: LocalizedError, Equatable, Sendable {
    case missingCleanupKey(CleanupProvider)
    case emptyAudio
    case emptyTranscript
    case httpError(stage: String, statusCode: Int, message: String)
    case invalidResponse(stage: String)

    public var errorDescription: String? {
        switch self {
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
    private static let openAIEndpoint = URL(string: "https://api.openai.com/v1/responses")!
    private static let anthropicEndpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let anthropicVersion = "2023-06-01"
    private static let openAIPromptCacheKey = "dictation-sol-fast-medium-v1"
    private static let anthropicPrimaryModel = "claude-sonnet-5-5"
    private static let anthropicFallbackModel = "claude-sonnet-5"
    private static let cleanupTimeoutSeconds: TimeInterval = 25
    private static let keyCheckTimeoutSeconds: TimeInterval = 10
    private static let wavHeaderSize = 44

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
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

        if config.provider == .applePrivateCloud {
            let cleaned = try await ApplePrivateCloudCleaner.clean(trimmedTranscript, config: config)
            return (text: cleaned, cachedTokens: nil)
        }

        if config.provider == .appleIntelligence {
            let cleaned = try await AppleOnDeviceCleaner.clean(trimmedTranscript, config: config)
            return (text: cleaned, cachedTokens: nil)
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
        case .applePrivateCloud:
            let cleaned = try await ApplePrivateCloudCleaner.clean(trimmedTranscript, config: config)
            return (text: cleaned, cachedTokens: nil)
        case .appleIntelligence:
            let cleaned = try await AppleOnDeviceCleaner.clean(trimmedTranscript, config: config)
            return (text: cleaned, cachedTokens: nil)
        }
    }

    public func run(
        wavURL: URL,
        config: DictationConfig,
        keys: APIKeys,
        onStage: (@Sendable (PipelineStage) -> Void)? = nil,
        localTranscriber: (@Sendable (URL, DictationConfig) async throws -> String)? = nil,
        localCleaner: (@Sendable (String, DictationConfig) async throws -> String)? = nil,
        privateCloudCleaner: (@Sendable (String, DictationConfig) async throws -> String)? = nil
    ) async throws -> DictationResult {
        // Local PCM16 energy gate before invoking on-device STT.
        _ = try loadAudibleWAV(from: wavURL)

        onStage?(.transcribing)
        let transcriptionStart = ContinuousClock.now
        let rawTranscript: String
        if let localTranscriber {
            rawTranscript = try await localTranscriber(wavURL, config)
        } else {
            rawTranscript = try await Self.defaultLocalTranscribe(wavURL: wavURL, config: config)
        }
        let trimmedRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }
        let transcriptionMs = millisecondsElapsed(since: transcriptionStart)

        if config.provider == .applePrivateCloud {
            onStage?(.cleaningUp)
            let cleanupStart = ContinuousClock.now
            do {
                let cleanedText: String
                if let privateCloudCleaner {
                    cleanedText = try await privateCloudCleaner(trimmedRaw, config)
                } else {
                    cleanedText = try await ApplePrivateCloudCleaner.clean(trimmedRaw, config: config)
                }
                let finalCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanupMs = millisecondsElapsed(since: cleanupStart)
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: finalCleaned.isEmpty ? trimmedRaw : finalCleaned,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: cleanupMs,
                    cachedInputTokens: nil,
                    usedOfflineFallback: finalCleaned.isEmpty
                )
            } catch let error as ApplePrivateCloudCleanupError {
                switch error {
                case .recoverableFallback:
                    return await offlineCleanupFallback(
                        rawTranscript: trimmedRaw,
                        config: config,
                        transcriptionMs: transcriptionMs,
                        localCleaner: localCleaner
                    )
                case .unavailable:
                    throw error
                }
            }
        }

        if config.provider == .appleIntelligence {
            onStage?(.cleaningUp)
            let cleanupStart = ContinuousClock.now
            do {
                let cleanedText: String
                if let localCleaner {
                    cleanedText = try await localCleaner(trimmedRaw, config)
                } else {
                    cleanedText = try await AppleOnDeviceCleaner.clean(trimmedRaw, config: config)
                }
                let finalCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanupMs = millisecondsElapsed(since: cleanupStart)
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: finalCleaned.isEmpty ? trimmedRaw : finalCleaned,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: cleanupMs,
                    cachedInputTokens: nil,
                    usedOfflineFallback: finalCleaned.isEmpty
                )
            } catch let error as AppleOnDeviceCleanupError {
                switch error {
                case .recoverableFallback:
                    // Guardrail refusal or context overflow: preserve the user's dictated text.
                    return DictationResult(
                        rawTranscript: trimmedRaw,
                        cleanedText: trimmedRaw,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: millisecondsElapsed(since: cleanupStart),
                        cachedInputTokens: nil,
                        usedOfflineFallback: true
                    )
                case .unavailable:
                    // Apple Intelligence disabled or not eligible: surface clear setup guidance.
                    throw error
                }
            }
        }

        let cleanupKey = keys.cleanupKey(for: config.provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanupKey.isEmpty else {
            // No cloud cleanup key configured: default to raw local transcript (or Apple On-Device if enabled).
            return await offlineCleanupFallback(
                rawTranscript: trimmedRaw,
                config: config,
                transcriptionMs: transcriptionMs,
                localCleaner: localCleaner
            )
        }

        onStage?(.cleaningUp)
        let cleanupStart = ContinuousClock.now
        do {
            let (cleanedText, cachedTokens) = try await cleanupTranscript(
                trimmedRaw,
                config: config,
                apiKey: cleanupKey
            )
            let cleanupMs = millisecondsElapsed(since: cleanupStart)
            return DictationResult(
                rawTranscript: trimmedRaw,
                cleanedText: cleanedText,
                transcriptionMs: transcriptionMs,
                cleanupMs: cleanupMs,
                cachedInputTokens: cachedTokens,
                usedOfflineFallback: false
            )
        } catch {
            if Self.isOfflineConnectivityError(error) {
                return await offlineCleanupFallback(
                    rawTranscript: trimmedRaw,
                    config: config,
                    transcriptionMs: transcriptionMs,
                    localCleaner: localCleaner
                )
            }
            throw error
        }
    }

    private func offlineCleanupFallback(
        rawTranscript: String,
        config: DictationConfig,
        transcriptionMs: Int,
        localCleaner: (@Sendable (String, DictationConfig) async throws -> String)?
    ) async -> DictationResult {
        if config.fallbackToAppleOnDeviceCleanup {
            if let localCleaner {
                let cleanupStart = ContinuousClock.now
                if let cleaned = try? await localCleaner(rawTranscript, config) {
                    let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return DictationResult(
                            rawTranscript: rawTranscript,
                            cleanedText: trimmed,
                            transcriptionMs: transcriptionMs,
                            cleanupMs: millisecondsElapsed(since: cleanupStart),
                            cachedInputTokens: nil,
                            usedOfflineFallback: true
                        )
                    }
                }
            } else if AppleOnDeviceCleaner.availability().isAvailable {
                let cleanupStart = ContinuousClock.now
                if let cleaned = try? await AppleOnDeviceCleaner.clean(rawTranscript, config: config) {
                    let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return DictationResult(
                            rawTranscript: rawTranscript,
                            cleanedText: trimmed,
                            transcriptionMs: transcriptionMs,
                            cleanupMs: millisecondsElapsed(since: cleanupStart),
                            cachedInputTokens: nil,
                            usedOfflineFallback: true
                        )
                    }
                }
            }
        }

        return DictationResult(
            rawTranscript: rawTranscript,
            cleanedText: rawTranscript,
            transcriptionMs: transcriptionMs,
            cleanupMs: 0,
            cachedInputTokens: nil,
            usedOfflineFallback: true
        )
    }

    public static func isOfflineConnectivityError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .timedOut,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .dataNotAllowed,
                 .internationalRoamingOff:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return isOfflineConnectivityError(URLError(URLError.Code(rawValue: nsError.code)))
        }
        return false
    }

    private static func defaultLocalTranscribe(wavURL: URL, config: DictationConfig) async throws -> String {
        let languageCode = DictationLanguage.resolved(from: config.language).rawValue
        if config.transcriptionEngine == .cohereNano,
           let installed = CohereNanoModelStore.installed() {
            let tokenID = CohereNanoModelStore.tokenID(for: languageCode)
            return try await Task.detached(priority: .userInitiated) {
                let runtime = try CohereNanoRuntime(installed: installed)
                return try runtime.transcribe(audioURL: wavURL, languageTokenID: tokenID)
            }.value
        }

        let vocabTerms = config.effectiveVocabulary.keys.sorted()
        return try await AppleOnDeviceTranscriber.transcribe(
            wavURL: wavURL,
            languageCode: languageCode,
            vocabularyTerms: vocabTerms
        )
    }

    private func loadAudibleWAV(from wavURL: URL) throws -> (Data, AudioEnergyMetrics) {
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
        return (wavData, energy)
    }

    // MARK: - Lightweight API Key Verification

    public func verifyCleanupKey(provider: CleanupProvider, apiKey: String) async -> KeyCheckResult {
        if provider == .applePrivateCloud {
            let status = ApplePrivateCloudCleaner.availability()
            return KeyCheckResult(isValid: status.isAvailable, detail: status.shortStatus)
        }
        if provider == .appleIntelligence {
            let status = AppleOnDeviceCleaner.availability()
            return KeyCheckResult(isValid: status.isAvailable, detail: status.shortStatus)
        }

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
        case .applePrivateCloud:
            let status = ApplePrivateCloudCleaner.availability()
            return KeyCheckResult(isValid: status.isAvailable, detail: status.shortStatus)
        case .appleIntelligence:
            let status = AppleOnDeviceCleaner.availability()
            return KeyCheckResult(isValid: status.isAvailable, detail: status.shortStatus)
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

        let vocabJSON = Self.encodeVocabularyJSON(config.effectiveVocabulary)
        return "\(assembledPrompt)\n\n<vocabulary>\n\(vocabJSON)\n</vocabulary>"
    }

    func buildTranscriptUserText(_ rawTranscript: String) -> String {
        "<transcript>\n\(rawTranscript)\n</transcript>"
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
            let candidateMessages = outputItems.filter { ($0["type"] as? String) == "message" }
            let targetItem = candidateMessages.last ?? outputItems.last(where: { $0["content"] is [[String: Any]] })

            if let contentBlocks = targetItem?["content"] as? [[String: Any]] {
                let textParts = contentBlocks.compactMap { $0["text"] as? String }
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
