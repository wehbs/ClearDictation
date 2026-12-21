import Foundation
import os

public enum DictationPipelineError: LocalizedError, Equatable, Sendable {
    case emptyAudio
    case emptyTranscript

    public var errorDescription: String? {
        switch self {
        case .emptyAudio:
            "No audio was recorded."
        case .emptyTranscript:
            "Transcription returned empty text."
        }
    }
}

public struct DictationPipeline: Sendable {
    public typealias LocalTranscriber = @Sendable (URL, DictationConfig) async throws -> String
    public typealias LocalTranscriberWithEngine = @Sendable (URL, DictationConfig) async throws -> LocalTranscriptionOutput
    public typealias LocalCleaner = @Sendable (String, DictationConfig) async throws -> String
    public typealias LocalCleanupCleaner = @Sendable (String, DictationConfig) async throws -> String
    public typealias PrivateCloudCleaner = @Sendable (String, DictationConfig) async throws -> String
    public typealias OpenAICleaner = @Sendable (String, DictationConfig) async throws -> (text: String, cachedTokens: Int?)
    public typealias OpenAIAudioTranscriber = @Sendable (URL, DictationConfig) async throws -> (text: String, cachedTokens: Int?)
    public typealias GeminiAudioTranscriber = @Sendable (URL, DictationConfig) async throws -> (text: String, cachedTokens: Int?)

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "Pipeline")

    public init() {}

    public func cleanupTranscript(
        _ rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) async throws -> (text: String, cachedTokens: Int?) {
        let trimmedTranscript = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTranscript.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }

        switch config.provider {
        case .applePrivateCloud:
            return try await ApplePrivateCloudCleaner.cleanWithUsage(
                trimmedTranscript,
                config: config,
                cursorContext: cursorContext
            )
        case .localCleanup:
            if LocalCleanupPromptBuilder.shouldBypassForNonEnglish(
                transcript: trimmedTranscript,
                languageCode: config.language
            ) {
                return (text: trimmedTranscript, cachedTokens: nil)
            }
            let cleaned = try await LocalCleanupRuntimeCache.shared.clean(
                rawTranscript: trimmedTranscript,
                config: config,
                cursorContext: cursorContext
            )
            return (text: cleaned, cachedTokens: nil)
        case .appleIntelligence:
            let cleaned = try await AppleOnDeviceCleaner.clean(
                trimmedTranscript,
                config: config,
                cursorContext: cursorContext
            )
            return (text: cleaned, cachedTokens: nil)
        case .chatGPT, .openAIFast, .openAIAudio:
            let result = try await OpenAIResponsesClient.cleanTextStreaming(
                trimmedTranscript,
                config: config,
                cursorContext: cursorContext
            )
            return (text: result.text, cachedTokens: result.cachedTokens)
        case .geminiAudio:
            let result = try await GeminiAudioClient.cleanTextStreaming(
                trimmedTranscript,
                config: config,
                cursorContext: cursorContext
            )
            return (text: result.text, cachedTokens: result.cachedTokens)
        case .off:
            return (text: trimmedTranscript, cachedTokens: nil)
        }
    }

    public func run(
        wavURL: URL,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        onStage: (@Sendable (PipelineStage) -> Void)? = nil,
        onPartialCleanup: (@Sendable (String) -> Void)? = nil,
        onStreamingReset: (@Sendable () -> Void)? = nil,
        localTranscriber: LocalTranscriber? = nil,
        localTranscriberWithEngine: LocalTranscriberWithEngine? = nil,
        localCleaner: LocalCleaner? = nil,
        localCleanupCleaner: LocalCleanupCleaner? = nil,
        beforeLocalCleanupLoad: (@Sendable () async -> Void)? = nil,
        onLocalCleanupLoadingChanged: (@Sendable (Bool) -> Void)? = nil,
        privateCloudCleaner: PrivateCloudCleaner? = nil,
        openAICleaner: OpenAICleaner? = nil,
        openAIAudioTranscriber: OpenAIAudioTranscriber? = nil,
        geminiAudioTranscriber: GeminiAudioTranscriber? = nil
    ) async throws -> DictationResult {
        // Local PCM16 energy gate before invoking on-device STT or uploading audio.
        try validateAudibleWAV(at: wavURL)

        // Direct single-pass native audio modes (OpenAI Audio `gpt-6.3-astra`, Gemini Audio `gemini-helium`)
        // skip local STT completely.
        if config.provider.usesDirectAudio {
            onStage?(.transcribing)
            let start = ContinuousClock.now
            let response: (text: String, cachedTokens: Int?)
            let appliedClientSnippetFallback: Bool
            switch config.provider {
            case .openAIAudio:
                if let openAIAudioTranscriber {
                    response = try await openAIAudioTranscriber(wavURL, config)
                    appliedClientSnippetFallback = false
                } else {
                    let res = try await OpenAIResponsesClient.transcribeAndCleanAudioStreaming(
                        wavURL: wavURL,
                        config: config,
                        cursorContext: cursorContext,
                        onPartialText: onPartialCleanup
                    )
                    response = (text: res.text, cachedTokens: res.cachedTokens)
                    appliedClientSnippetFallback = true
                }
            case .geminiAudio:
                if let geminiAudioTranscriber {
                    response = try await geminiAudioTranscriber(wavURL, config)
                    appliedClientSnippetFallback = false
                } else {
                    let res = try await GeminiAudioClient.transcribeAndCleanAudioStreaming(
                        wavURL: wavURL,
                        config: config,
                        cursorContext: cursorContext,
                        onPartialText: onPartialCleanup
                    )
                    response = (text: res.text, cachedTokens: res.cachedTokens)
                    appliedClientSnippetFallback = true
                }
            default:
                throw DictationPipelineError.emptyTranscript
            }
            let trimmedOutput = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedOutput.isEmpty else {
                onStreamingReset?()
                throw DictationPipelineError.emptyTranscript
            }
            let finalCleaned = appliedClientSnippetFallback
                ? trimmedOutput
                : Self.applySnippetFallback(to: trimmedOutput, config: config, rawTranscript: nil)
            let elapsedMs = millisecondsElapsed(since: start)
            return DictationResult(
                rawTranscript: finalCleaned,
                cleanedText: finalCleaned,
                transcriptionEngine: nil,
                transcriptionMs: 0,
                cleanupMs: elapsedMs,
                cachedInputTokens: response.cachedTokens,
                usedOfflineFallback: false,
                cleanupOutcome: .cleaned,
                fallbackReason: nil,
                attemptedCloudMs: elapsedMs
            )
        }

        onStage?(.transcribing)
        let transcriptionStart = ContinuousClock.now
        let transcriptionOutput: LocalTranscriptionOutput
        if let localTranscriberWithEngine {
            transcriptionOutput = try await localTranscriberWithEngine(wavURL, config)
        } else if let localTranscriber {
            let text = try await localTranscriber(wavURL, config)
            transcriptionOutput = LocalTranscriptionOutput(text: text, engine: config.transcriptionEngine)
        } else {
            transcriptionOutput = try await Self.defaultLocalTranscribe(wavURL: wavURL, config: config)
        }
        let actualEngine = transcriptionOutput.engine
        let trimmedRaw = transcriptionOutput.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }
        let transcriptionMs = millisecondsElapsed(since: transcriptionStart)

        switch config.provider {
        case .applePrivateCloud:
            if privateCloudCleaner == nil {
                if ApplePrivateCloudCleaner.isDefinitelyOffline {
                    return try await offlineCleanupFallback(
                        rawTranscript: trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        onStage: onStage,
                        localCleaner: localCleaner,
                        localCleanupCleaner: localCleanupCleaner,
                        beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                        onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                        fallbackReason: .offline,
                        fallbackDetail: "No internet connection.",
                        attemptedCloudMs: nil
                    )
                }
                let pccAvailability = ApplePrivateCloudCleaner.preflightAvailability()
                switch pccAvailability {
                case .quotaLimitReached(let resetDate):
                    let detail: String
                    if let resetDate,
                       let resetClause = ApplePrivateCloudAvailability.formattedResetClause(for: resetDate)
                    {
                        detail = "Private Cloud daily limit reached (\(resetClause))."
                    } else {
                        detail = "Private Cloud daily limit reached."
                    }
                    return try await offlineCleanupFallback(
                        rawTranscript: trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        onStage: onStage,
                        localCleaner: localCleaner,
                        localCleanupCleaner: localCleanupCleaner,
                        beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                        onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                        fallbackReason: .quotaLimitReached,
                        fallbackDetail: detail,
                        attemptedCloudMs: nil
                    )
                case .deviceNotEligible, .requiresIOS27:
                    return try await offlineCleanupFallback(
                        rawTranscript: trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        onStage: onStage,
                        localCleaner: localCleaner,
                        localCleanupCleaner: localCleanupCleaner,
                        beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                        onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                        fallbackReason: .unavailable,
                        fallbackDetail: pccAvailability.shortStatus,
                        attemptedCloudMs: nil
                    )
                case .systemNotReady:
                    if AppleOnDeviceCleaner.availability() == .appleIntelligenceNotEnabled {
                        return try await offlineCleanupFallback(
                            rawTranscript: trimmedRaw,
                            config: config,
                            cursorContext: cursorContext,
                            transcriptionEngine: actualEngine,
                            transcriptionMs: transcriptionMs,
                            onStage: onStage,
                            localCleaner: localCleaner,
                            localCleanupCleaner: localCleanupCleaner,
                            beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                            onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                            fallbackReason: .unavailable,
                            fallbackDetail: AppleOnDeviceAvailability.appleIntelligenceNotEnabled.shortStatus,
                            attemptedCloudMs: nil
                        )
                    }
                case .available:
                    break
                }
            }
            onStage?(.cleaningUp)
            let cleanupStart = ContinuousClock.now
            struct PartialStreamGate: Sendable {
                var closed = false
                var emitted = false
            }
            let partialGate = OSAllocatedUnfairLock(initialState: PartialStreamGate())
            do {
                let cleanedText: String
                let cachedTokens: Int?
                let appliedClientSnippetFallback: Bool
                if let privateCloudCleaner {
                    cleanedText = try await privateCloudCleaner(trimmedRaw, config)
                    cachedTokens = nil
                    appliedClientSnippetFallback = false
                } else if let onPartialCleanup {
                    let pccResult = try await ApplePrivateCloudCleaner.cleanStreaming(
                        trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        onPartialText: { partial in
                            let shouldForward = partialGate.withLock { state -> Bool in
                                guard !state.closed else { return false }
                                state.emitted = true
                                return true
                            }
                            if shouldForward {
                                onPartialCleanup(partial)
                            }
                        }
                    )
                    cleanedText = pccResult.text
                    cachedTokens = pccResult.cachedTokens
                    appliedClientSnippetFallback = true
                } else {
                    let pccResult = try await ApplePrivateCloudCleaner.cleanWithUsage(
                        trimmedRaw,
                        config: config,
                        cursorContext: cursorContext
                    )
                    cleanedText = pccResult.text
                    cachedTokens = pccResult.cachedTokens
                    appliedClientSnippetFallback = true
                }
                let trimmedCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let cloudElapsedMs = millisecondsElapsed(since: cleanupStart)
                guard !trimmedCleaned.isEmpty else {
                    let shouldReset = partialGate.withLock { state -> Bool in
                        state.closed = true
                        return state.emitted || onPartialCleanup != nil
                    }
                    if shouldReset {
                        onStreamingReset?()
                    }
                    return try await offlineCleanupFallback(
                        rawTranscript: trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        onStage: onStage,
                        localCleaner: localCleaner,
                        localCleanupCleaner: localCleanupCleaner,
                        beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                        onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                        fallbackReason: .emptyResponse,
                        fallbackDetail: "Private Cloud returned empty text.",
                        attemptedCloudMs: cloudElapsedMs
                    )
                }
                let finalCleaned = appliedClientSnippetFallback
                    ? trimmedCleaned
                    : Self.applySnippetFallback(to: trimmedCleaned, config: config, rawTranscript: trimmedRaw)
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: finalCleaned,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: cloudElapsedMs,
                    cachedInputTokens: cachedTokens,
                    usedOfflineFallback: false,
                    cleanupOutcome: .cleaned,
                    fallbackReason: nil,
                    attemptedCloudMs: cloudElapsedMs
                )
            } catch let error as ApplePrivateCloudCleanupError {
                // Any Private Cloud unavailability (ineligible device, Apple Intelligence off,
                // quota reached, offline, guardrail refusal, or transient error) falls back cleanly
                // instead of discarding the user's dictated speech. When PCC's server-side guardrail
                // refuses benign dictation, automatically retry with Clear Local when installed.
                let cloudElapsedMs = millisecondsElapsed(since: cleanupStart)
                let shouldReset = partialGate.withLock { state -> Bool in
                    state.closed = true
                    return state.emitted || onPartialCleanup != nil
                }
                if shouldReset {
                    onStreamingReset?()
                }
                return try await offlineCleanupFallback(
                    rawTranscript: trimmedRaw,
                    config: config,
                    cursorContext: cursorContext,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    onStage: onStage,
                    localCleaner: localCleaner,
                    localCleanupCleaner: localCleanupCleaner,
                    beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                    onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                    allowOnDeviceForGuardrail: error.isGuardrailRefusal,
                    fallbackReason: error.fallbackReason,
                    fallbackDetail: error.fallbackDetail,
                    attemptedCloudMs: cloudElapsedMs
                )
            }

        case .localCleanup:
            if LocalCleanupPromptBuilder.shouldBypassForNonEnglish(
                transcript: trimmedRaw,
                languageCode: config.language
            ) {
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: trimmedRaw,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: 0,
                    cachedInputTokens: nil,
                    usedOfflineFallback: false,
                    cleanupOutcome: .off,
                    fallbackReason: nil,
                    attemptedCloudMs: nil
                )
            }
            if localCleanupCleaner == nil {
                if !LocalCleanupModelStore.isKeyboardEligible() {
                    return DictationResult(
                        rawTranscript: trimmedRaw,
                        cleanedText: trimmedRaw,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: 0,
                        cachedInputTokens: nil,
                        usedOfflineFallback: true,
                        cleanupOutcome: .rawFallback,
                        fallbackReason: .unavailable,
                        fallbackDetail: LocalCleanupRuntimeError.hardwareUnsupported.localizedDescription,
                        attemptedCloudMs: nil
                    )
                }
                if LocalCleanupModelStore.makeLoadGuard().lastLoadWasInterrupted {
                    return DictationResult(
                        rawTranscript: trimmedRaw,
                        cleanedText: trimmedRaw,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: 0,
                        cachedInputTokens: nil,
                        usedOfflineFallback: true,
                        cleanupOutcome: .rawFallback,
                        fallbackReason: .unavailable,
                        fallbackDetail: LocalCleanupRuntimeError.keyboardLoadPaused.localizedDescription,
                        attemptedCloudMs: nil
                    )
                }
                guard LocalCleanupModelStore.installed() != nil else {
                    return DictationResult(
                        rawTranscript: trimmedRaw,
                        cleanedText: trimmedRaw,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: 0,
                        cachedInputTokens: nil,
                        usedOfflineFallback: true,
                        cleanupOutcome: .rawFallback,
                        fallbackReason: .unavailable,
                        fallbackDetail: LocalCleanupRuntimeError.modelNotInstalled.localizedDescription,
                        attemptedCloudMs: nil
                    )
                }
            }
            onStage?(.cleaningUp)
            let cleanupStart = ContinuousClock.now
            struct LocalCleanupStreamGate: Sendable {
                var closed = false
                var emitted = false
            }
            let partialGate = OSAllocatedUnfairLock(initialState: LocalCleanupStreamGate())
            do {
                let cleanedText: String
                let appliedClientSnippetFallback: Bool
                let localCleanupMetrics: LocalCleanupMetrics?
                if let localCleanupCleaner {
                    cleanedText = try await localCleanupCleaner(trimmedRaw, config)
                    appliedClientSnippetFallback = false
                    localCleanupMetrics = nil
                } else {
                    let partialForwarder: (@Sendable (String) -> Void)? = if let onPartialCleanup {
                        { partial in
                            let shouldForward = partialGate.withLock { state -> Bool in
                                guard !state.closed else { return false }
                                state.emitted = true
                                return true
                            }
                            if shouldForward {
                                onPartialCleanup(partial)
                            }
                        }
                    } else {
                        nil
                    }
                    let work = Task.detached(priority: .userInitiated) {
                        try await LocalCleanupRuntimeCache.shared.cleanWithMetrics(
                            rawTranscript: trimmedRaw,
                            config: config,
                            cursorContext: cursorContext,
                            beforeLoad: {
                                _ = await CohereNanoBatchRuntimeCache.shared.evictIfIdleForPeer()
                                await beforeLocalCleanupLoad?()
                            },
                            onPartialText: partialForwarder,
                            onModelLoadStateChanged: onLocalCleanupLoadingChanged
                        )
                    }
                    let output = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                    cleanedText = output.text
                    localCleanupMetrics = output.metrics
                    appliedClientSnippetFallback = true
                }
                let trimmedCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanupMs = millisecondsElapsed(since: cleanupStart)
                let isEmpty = trimmedCleaned.isEmpty
                if isEmpty {
                    let shouldReset = partialGate.withLock { state -> Bool in
                        state.closed = true
                        return state.emitted || onPartialCleanup != nil
                    }
                    if shouldReset {
                        onStreamingReset?()
                    }
                }
                let finalCleaned = isEmpty
                    ? trimmedRaw
                    : (appliedClientSnippetFallback
                        ? trimmedCleaned
                        : Self.applySnippetFallback(to: trimmedCleaned, config: config, rawTranscript: trimmedRaw))
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: finalCleaned,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: cleanupMs,
                    cachedInputTokens: nil,
                    usedOfflineFallback: isEmpty,
                    cleanupOutcome: isEmpty ? .rawFallback : .cleaned,
                    fallbackReason: isEmpty ? .emptyResponse : nil,
                    fallbackDetail: isEmpty ? "Clear Local returned empty text." : nil,
                    attemptedCloudMs: nil,
                    localCleanupMetrics: localCleanupMetrics
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as LocalCleanupRuntimeError {
                let shouldReset = partialGate.withLock { state -> Bool in
                    state.closed = true
                    return state.emitted || onPartialCleanup != nil
                }
                if shouldReset {
                    onStreamingReset?()
                }
                let reason: CleanupFallbackReason
                switch error {
                case .modelNotInstalled, .hardwareUnsupported, .keyboardLoadPaused, .lowMemoryHeadroom, .neuralEngineUnavailable, .verificationInconclusive:
                    reason = .unavailable
                case .invalidResourceSize, .invalidTokenizer, .invalidModelShape, .nonFiniteLogits, .missingOutput:
                    reason = .error
                }
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: trimmedRaw,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: millisecondsElapsed(since: cleanupStart),
                    cachedInputTokens: nil,
                    usedOfflineFallback: true,
                    cleanupOutcome: .rawFallback,
                    fallbackReason: reason,
                    fallbackDetail: Self.normalizedFallbackDetail(error.localizedDescription),
                    attemptedCloudMs: nil
                )
            } catch {
                let shouldReset = partialGate.withLock { state -> Bool in
                    state.closed = true
                    return state.emitted || onPartialCleanup != nil
                }
                if shouldReset {
                    onStreamingReset?()
                }
                Self.logger.error("local-cleanup failed: \(error.localizedDescription, privacy: .public)")
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: trimmedRaw,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: millisecondsElapsed(since: cleanupStart),
                    cachedInputTokens: nil,
                    usedOfflineFallback: true,
                    cleanupOutcome: .rawFallback,
                    fallbackReason: .error,
                    fallbackDetail: Self.normalizedFallbackDetail(error.localizedDescription),
                    attemptedCloudMs: nil
                )
            }

        case .appleIntelligence:
            if localCleaner == nil {
                let onDeviceAvailability = AppleOnDeviceCleaner.availability()
                if !onDeviceAvailability.isAvailable {
                    return DictationResult(
                        rawTranscript: trimmedRaw,
                        cleanedText: trimmedRaw,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: 0,
                        cachedInputTokens: nil,
                        usedOfflineFallback: true,
                        cleanupOutcome: .rawFallback,
                        fallbackReason: .unavailable,
                        fallbackDetail: Self.normalizedFallbackDetail(onDeviceAvailability.shortStatus),
                        attemptedCloudMs: nil
                    )
                }
            }
            onStage?(.cleaningUp)
            let cleanupStart = ContinuousClock.now
            do {
                let cleanedText: String
                let appliedClientSnippetFallback: Bool
                if let localCleaner {
                    cleanedText = try await localCleaner(trimmedRaw, config)
                    appliedClientSnippetFallback = false
                } else {
                    cleanedText = try await AppleOnDeviceCleaner.clean(
                        trimmedRaw,
                        config: config,
                        cursorContext: cursorContext
                    )
                    appliedClientSnippetFallback = true
                }
                let trimmedCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanupMs = millisecondsElapsed(since: cleanupStart)
                let isEmpty = trimmedCleaned.isEmpty
                let finalCleaned = isEmpty
                    ? trimmedRaw
                    : (appliedClientSnippetFallback
                        ? trimmedCleaned
                        : Self.applySnippetFallback(to: trimmedCleaned, config: config, rawTranscript: trimmedRaw))
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: finalCleaned,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: cleanupMs,
                    cachedInputTokens: nil,
                    usedOfflineFallback: isEmpty,
                    cleanupOutcome: isEmpty ? .rawFallback : .cleaned,
                    fallbackReason: isEmpty ? .emptyResponse : nil,
                    fallbackDetail: isEmpty ? "On-device model returned empty text." : nil,
                    attemptedCloudMs: nil
                )
            } catch let error as AppleOnDeviceCleanupError {
                switch error {
                case .recoverableFallback:
                    return DictationResult(
                        rawTranscript: trimmedRaw,
                        cleanedText: trimmedRaw,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: millisecondsElapsed(since: cleanupStart),
                        cachedInputTokens: nil,
                        usedOfflineFallback: true,
                        cleanupOutcome: .rawFallback,
                        fallbackReason: error.fallbackReason,
                        fallbackDetail: Self.normalizedFallbackDetail(error.fallbackDetail),
                        attemptedCloudMs: nil
                    )
                case .unavailable:
                    return DictationResult(
                        rawTranscript: trimmedRaw,
                        cleanedText: trimmedRaw,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: 0,
                        cachedInputTokens: nil,
                        usedOfflineFallback: true,
                        cleanupOutcome: .rawFallback,
                        fallbackReason: .unavailable,
                        fallbackDetail: Self.normalizedFallbackDetail(error.fallbackDetail),
                        attemptedCloudMs: nil
                    )
                }
            }

        case .chatGPT, .openAIFast:
            if openAICleaner == nil {
                if config.provider == .chatGPT, let issue = ChatGPTSessionStore.shared.status.issue {
                    throw OpenAIClientError.chatGPT(issue)
                }
                if config.provider.requiresOpenAIAPIKey && !SharedKeychain.shared.hasOpenAIAPIKey() {
                    throw OpenAIClientError.missingAPIKey
                }
                if ApplePrivateCloudCleaner.isDefinitelyOffline {
                    return try await offlineCleanupFallback(
                        rawTranscript: trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        onStage: onStage,
                        localCleaner: localCleaner,
                        localCleanupCleaner: localCleanupCleaner,
                        beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                        onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                        fallbackReason: .offline,
                        fallbackDetail: "No internet connection.",
                        attemptedCloudMs: nil
                    )
                }
            }
            onStage?(.cleaningUp)
            let cleanupStart = ContinuousClock.now
            struct OpenAIPartialGate: Sendable {
                var closed = false
                var emitted = false
            }
            let partialGate = OSAllocatedUnfairLock(initialState: OpenAIPartialGate())
            do {
                let cleanedText: String
                let cachedTokens: Int?
                let appliedClientSnippetFallback: Bool
                if let openAICleaner {
                    let res = try await openAICleaner(trimmedRaw, config)
                    cleanedText = res.text
                    cachedTokens = res.cachedTokens
                    appliedClientSnippetFallback = false
                } else {
                    let partialForwarder: (@Sendable (String) -> Void)? = if let onPartialCleanup {
                        { partial in
                            let shouldForward = partialGate.withLock { state -> Bool in
                                guard !state.closed else { return false }
                                state.emitted = true
                                return true
                            }
                            if shouldForward {
                                onPartialCleanup(partial)
                            }
                        }
                    } else {
                        nil
                    }
                    let res = try await OpenAIResponsesClient.cleanTextStreaming(
                        trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        onPartialText: partialForwarder
                    )
                    cleanedText = res.text
                    cachedTokens = res.cachedTokens
                    appliedClientSnippetFallback = true
                }
                let trimmedCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let cloudElapsedMs = millisecondsElapsed(since: cleanupStart)
                guard !trimmedCleaned.isEmpty else {
                    let shouldReset = partialGate.withLock { state -> Bool in
                        state.closed = true
                        return state.emitted || onPartialCleanup != nil
                    }
                    if shouldReset {
                        onStreamingReset?()
                    }
                    return try await offlineCleanupFallback(
                        rawTranscript: trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        onStage: onStage,
                        localCleaner: localCleaner,
                        localCleanupCleaner: localCleanupCleaner,
                        beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                        onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                        fallbackReason: .emptyResponse,
                        fallbackDetail: "OpenAI returned empty text.",
                        attemptedCloudMs: cloudElapsedMs
                    )
                }
                let finalCleaned = appliedClientSnippetFallback
                    ? trimmedCleaned
                    : Self.applySnippetFallback(to: trimmedCleaned, config: config, rawTranscript: trimmedRaw)
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: finalCleaned,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: cloudElapsedMs,
                    cachedInputTokens: cachedTokens,
                    usedOfflineFallback: false,
                    cleanupOutcome: .cleaned,
                    fallbackReason: nil,
                    attemptedCloudMs: cloudElapsedMs
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let openAIError as OpenAIClientError where openAIError.isConfigurationError {
                let shouldReset = partialGate.withLock { state -> Bool in
                    state.closed = true
                    return state.emitted || onPartialCleanup != nil
                }
                if shouldReset {
                    onStreamingReset?()
                }
                throw openAIError
            } catch let openAIError as OpenAIClientError {
                let cloudElapsedMs = millisecondsElapsed(since: cleanupStart)
                let shouldReset = partialGate.withLock { state -> Bool in
                    state.closed = true
                    return state.emitted || onPartialCleanup != nil
                }
                if shouldReset {
                    onStreamingReset?()
                }
                return try await offlineCleanupFallback(
                    rawTranscript: trimmedRaw,
                    config: config,
                    cursorContext: cursorContext,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    onStage: onStage,
                    localCleaner: localCleaner,
                    localCleanupCleaner: localCleanupCleaner,
                    beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                    onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                    fallbackReason: openAIError.fallbackReason,
                    fallbackDetail: openAIError.fallbackDetail,
                    attemptedCloudMs: cloudElapsedMs
                )
            } catch {
                let cloudElapsedMs = millisecondsElapsed(since: cleanupStart)
                let shouldReset = partialGate.withLock { state -> Bool in
                    state.closed = true
                    return state.emitted || onPartialCleanup != nil
                }
                if shouldReset {
                    onStreamingReset?()
                }
                return try await offlineCleanupFallback(
                    rawTranscript: trimmedRaw,
                    config: config,
                    cursorContext: cursorContext,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    onStage: onStage,
                    localCleaner: localCleaner,
                    localCleanupCleaner: localCleanupCleaner,
                    beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                    onLocalCleanupLoadingChanged: onLocalCleanupLoadingChanged,
                    fallbackReason: .error,
                    fallbackDetail: error.localizedDescription,
                    attemptedCloudMs: cloudElapsedMs
                )
            }

        case .openAIAudio, .geminiAudio:
            // Handled above before local STT.
            throw DictationPipelineError.emptyTranscript

        case .off:
            return DictationResult(
                rawTranscript: trimmedRaw,
                cleanedText: trimmedRaw,
                transcriptionEngine: actualEngine,
                transcriptionMs: transcriptionMs,
                cleanupMs: 0,
                cachedInputTokens: nil,
                usedOfflineFallback: false,
                cleanupOutcome: .off,
                fallbackReason: nil,
                attemptedCloudMs: nil
            )
        }
    }

    private func offlineCleanupFallback(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext?,
        transcriptionEngine: TranscriptionEngine,
        transcriptionMs: Int,
        onStage: (@Sendable (PipelineStage) -> Void)?,
        localCleaner: LocalCleaner?,
        localCleanupCleaner: LocalCleanupCleaner? = nil,
        beforeLocalCleanupLoad: (@Sendable () async -> Void)? = nil,
        onLocalCleanupLoadingChanged: (@Sendable (Bool) -> Void)? = nil,
        allowOnDeviceForGuardrail: Bool = false,
        fallbackReason: CleanupFallbackReason,
        fallbackDetail: String? = nil,
        attemptedCloudMs: Int?
    ) async throws -> DictationResult {
        try Task.checkCancellation()

        var secondaryFailureNotes: [String] = []

        if config.fallbackToAppleOnDeviceCleanup || allowOnDeviceForGuardrail {
            // 1. Prefer Clear Local (custom QAT contextual model) when available for English.
            let clearLocalClosure: (@Sendable (String, DictationConfig) async throws -> (text: String, metrics: LocalCleanupMetrics?))?
            let clearLocalAppliesSnippetFallback: Bool
            if let localCleanupCleaner {
                clearLocalClosure = { transcript, cfg in
                    let cleaned = try await localCleanupCleaner(transcript, cfg)
                    return (cleaned, nil)
                }
                clearLocalAppliesSnippetFallback = false
            } else if localCleaner != nil {
                // Unit tests injecting only `localCleaner` explicitly target Apple On-Device fallback.
                clearLocalClosure = nil
                clearLocalAppliesSnippetFallback = false
            } else if LocalCleanupPromptBuilder.shouldBypassForNonEnglish(
                transcript: rawTranscript,
                languageCode: config.language
            ) {
                clearLocalClosure = nil
                clearLocalAppliesSnippetFallback = false
            } else if !LocalCleanupModelStore.isKeyboardEligible() {
                clearLocalClosure = nil
                clearLocalAppliesSnippetFallback = false
            } else if LocalCleanupModelStore.makeLoadGuard().lastLoadWasInterrupted {
                clearLocalClosure = nil
                clearLocalAppliesSnippetFallback = false
                secondaryFailureNotes.append("Clear Local fallback unavailable (\(LocalCleanupRuntimeError.keyboardLoadPaused.localizedDescription)).")
            } else if let installed = LocalCleanupModelStore.installed() {
                clearLocalClosure = { transcript, cfg in
                    let output = try await LocalCleanupRuntimeCache.shared.cleanWithMetrics(
                        rawTranscript: transcript,
                        config: cfg,
                        cursorContext: cursorContext,
                        installed: installed,
                        beforeLoad: {
                            _ = await CohereNanoBatchRuntimeCache.shared.evictIfIdleForPeer()
                            await beforeLocalCleanupLoad?()
                        },
                        onModelLoadStateChanged: onLocalCleanupLoadingChanged
                    )
                    return (output.text, output.metrics)
                }
                clearLocalAppliesSnippetFallback = true
            } else {
                clearLocalClosure = nil
                clearLocalAppliesSnippetFallback = false
            }

            if let clearLocalClosure {
                onStage?(.cleaningUp)
                let cleanupStart = ContinuousClock.now
                do {
                    let output = try await clearLocalClosure(rawTranscript, config)
                    let trimmed = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        let finalCleaned = clearLocalAppliesSnippetFallback
                            ? trimmed
                            : Self.applySnippetFallback(to: trimmed, config: config, rawTranscript: rawTranscript)
                        return DictationResult(
                            rawTranscript: rawTranscript,
                            cleanedText: finalCleaned,
                            transcriptionEngine: transcriptionEngine,
                            transcriptionMs: transcriptionMs,
                            cleanupMs: millisecondsElapsed(since: cleanupStart),
                            cachedInputTokens: nil,
                            usedOfflineFallback: true,
                            cleanupOutcome: .onDeviceFallback,
                            fallbackProvider: .localCleanup,
                            fallbackReason: fallbackReason,
                            fallbackDetail: Self.normalizedFallbackDetail(fallbackDetail),
                            attemptedCloudMs: attemptedCloudMs,
                            localCleanupMetrics: output.metrics
                        )
                    }
                    secondaryFailureNotes.append("Clear Local fallback returned empty text.")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    secondaryFailureNotes.append("Clear Local fallback failed (\(error.localizedDescription)).")
                }
            }

            // 2. Fall back to Apple On-Device (`SystemLanguageModel`) if Clear Local wasn't used
            //    (e.g., not downloaded, Spanish dictation, or Clear Local failed).
            let appleLocalClosure: LocalCleaner?
            let appleLocalAppliesSnippetFallback: Bool
            if let localCleaner {
                appleLocalClosure = localCleaner
                appleLocalAppliesSnippetFallback = false
            } else if localCleanupCleaner != nil {
                appleLocalClosure = nil
                appleLocalAppliesSnippetFallback = false
            } else {
                let localAvailability = AppleOnDeviceCleaner.availability()
                if localAvailability.isAvailable {
                    appleLocalClosure = { transcript, cfg in
                        try await AppleOnDeviceCleaner.clean(transcript, config: cfg, cursorContext: cursorContext)
                    }
                    appleLocalAppliesSnippetFallback = true
                } else {
                    appleLocalClosure = nil
                    appleLocalAppliesSnippetFallback = false
                    if secondaryFailureNotes.isEmpty {
                        secondaryFailureNotes.append("On-device fallback unavailable (\(localAvailability.shortStatus)).")
                    }
                }
            }

            if let appleLocalClosure {
                onStage?(.cleaningUp)
                let cleanupStart = ContinuousClock.now
                do {
                    let cleaned = try await appleLocalClosure(rawTranscript, config)
                    let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        let finalCleaned = appleLocalAppliesSnippetFallback
                            ? trimmed
                            : Self.applySnippetFallback(to: trimmed, config: config, rawTranscript: rawTranscript)
                        return DictationResult(
                            rawTranscript: rawTranscript,
                            cleanedText: finalCleaned,
                            transcriptionEngine: transcriptionEngine,
                            transcriptionMs: transcriptionMs,
                            cleanupMs: millisecondsElapsed(since: cleanupStart),
                            cachedInputTokens: nil,
                            usedOfflineFallback: true,
                            cleanupOutcome: .onDeviceFallback,
                            fallbackProvider: .appleIntelligence,
                            fallbackReason: fallbackReason,
                            fallbackDetail: Self.normalizedFallbackDetail(fallbackDetail),
                            attemptedCloudMs: attemptedCloudMs
                        )
                    }
                    secondaryFailureNotes.append("On-device fallback returned empty text.")
                } catch is CancellationError {
                    throw CancellationError()
                } catch let onDeviceError as AppleOnDeviceCleanupError {
                    secondaryFailureNotes.append("On-device fallback failed (\(onDeviceError.fallbackDetail)).")
                } catch {
                    secondaryFailureNotes.append("On-device fallback failed (\(error.localizedDescription)).")
                }
            }
        }

        try Task.checkCancellation()
        let secondaryFailureNote = secondaryFailureNotes.isEmpty ? nil : secondaryFailureNotes.joined(separator: " ")
        return DictationResult(
            rawTranscript: rawTranscript,
            cleanedText: rawTranscript,
            transcriptionEngine: transcriptionEngine,
            transcriptionMs: transcriptionMs,
            cleanupMs: 0,
            cachedInputTokens: nil,
            usedOfflineFallback: true,
            cleanupOutcome: .rawFallback,
            fallbackReason: fallbackReason,
            fallbackDetail: Self.combineFallbackDetail(primary: fallbackDetail, secondary: secondaryFailureNote),
            attemptedCloudMs: attemptedCloudMs
        )
    }

    private static func applySnippetFallback(
        to cleanedText: String,
        config: DictationConfig,
        rawTranscript: String?
    ) -> String {
        let snippets = config.effectiveSnippets
        guard !snippets.isEmpty, !cleanedText.isEmpty else {
            return cleanedText
        }
        return LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: cleanedText,
            snippets: snippets,
            rawTranscript: rawTranscript
        )
    }

    private static let maxFallbackDetailCharacters = 240

    private static func normalizedFallbackDetail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > maxFallbackDetailCharacters else {
            return collapsed
        }
        return String(collapsed.prefix(maxFallbackDetailCharacters - 1)) + "…"
    }

    private static func combineFallbackDetail(primary: String?, secondary: String?) -> String? {
        let cleanPrimary = normalizedFallbackDetail(primary)
        let cleanSecondary = normalizedFallbackDetail(secondary)
        switch (cleanPrimary, cleanSecondary) {
        case (let first?, let second?):
            let separator = first.hasSuffix(".") || first.hasSuffix("!") || first.hasSuffix("?") ? " " : ". "
            return normalizedFallbackDetail(first + separator + second)
        case (let first?, nil):
            return first
        case (nil, let second?):
            return second
        case (nil, nil):
            return nil
        }
    }

    private static let pendingTeardownEviction = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    /// Immediately and unconditionally releases any cached batch `CohereNanoRuntime` and
    /// `LocalCleanupRuntime` instances (e.g. on memory warnings).
    public static func releaseCachedBatchRuntime() {
        pendingTeardownEviction.withLock { task in
            task?.cancel()
            task = nil
        }
        Task {
            await CohereNanoBatchRuntimeCache.shared.evictNow()
            await LocalCleanupRuntimeCache.shared.evictNow()
        }
    }

    /// Cancels any pending teardown eviction timer once a new controller claims ownership.
    public static func cancelScheduledBatchEviction() {
        pendingTeardownEviction.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    /// Default teardown grace delay when keyboard memory headroom is healthy (`15 s`), allowing
    /// quick dismiss-and-reopen / app-switch cycles to reuse the warm runtime without a ~900 ms reload.
    public static let healthyTeardownEvictionGraceDelay: Duration = .seconds(15)
    /// Tight-headroom teardown grace delay (`2.5 s`) used when available RAM is below the co-residency
    /// floor (`72 MiB`), surviving `< 500 ms` split-screen VC recreations while reclaiming promptly.
    public static let tightTeardownEvictionGraceDelay: Duration = .milliseconds(2500)

    /// Selects the teardown eviction grace delay from the live keyboard memory snapshot.
    public static func recommendedTeardownEvictionGraceDelay(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot = .current(),
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Duration {
        if allowUnconstrainedZeroTelemetry && snapshot.footprint == 0 && snapshot.available == 0 {
            return healthyTeardownEvictionGraceDelay
        }
        return snapshot.available >= LocalCleanupModelStore.minimumKeyboardCoResidentHeadroom
            ? healthyTeardownEvictionGraceDelay
            : tightTeardownEvictionGraceDelay
    }

    /// Schedules an owner-epoch-guarded eviction after a grace window (`15 s` when headroom is healthy,
    /// `2.5 s` when tight), cancelled immediately if a new keyboard controller claims ownership.
    public static func scheduleOwnerGuardedBatchEviction(
        expectedOwnerEpoch: UInt64,
        graceDelay: Duration? = nil,
        coordinator: OnDeviceModelCoordinator = .shared
    ) {
        let resolvedDelay = graceDelay ?? recommendedTeardownEvictionGraceDelay()
        let task = Task {
            if resolvedDelay > .zero {
                try? await Task.sleep(for: resolvedDelay)
            }
            guard !Task.isCancelled, coordinator.isCurrentOwnerEpoch(expectedOwnerEpoch) else {
                return
            }
            await CohereNanoBatchRuntimeCache.shared.evictIfOwnerMatches(
                expectedEpoch: expectedOwnerEpoch,
                coordinator: coordinator
            )
            await LocalCleanupRuntimeCache.shared.evictIfOwnerMatches(
                expectedEpoch: expectedOwnerEpoch,
                coordinator: coordinator
            )
        }
        pendingTeardownEviction.withLock { existing in
            existing?.cancel()
            existing = task
        }
    }

    private actor CohereNanoBatchRuntimeCache {
        static let shared = CohereNanoBatchRuntimeCache()
        private static let idleTTL: Duration = .seconds(60)
        private static let deferredIdleRetryDelay: Duration = .seconds(5)

        private struct InFlightBatchLoad {
            let id: UUID
            let installed: CohereNanoModelStore.Installed
            let epoch: UInt64
            let task: Task<CohereNanoRuntime, Error>
        }

        private var cachedInstalled: CohereNanoModelStore.Installed?
        private var cachedRuntime: CohereNanoRuntime?
        private var evictionTask: Task<Void, Never>?
        private var generation: UInt64 = 0
        private var evictionEpoch: UInt64 = 0
        private var activeTranscribeCount = 0
        private var inFlightLoad: InFlightBatchLoad?
        nonisolated private let coordinator = OnDeviceModelCoordinator.shared

        init() {
            coordinator.registerEvictor(for: .cohereBatch) { [weak self] in
                await self?.evictIfIdleForPeer() ?? false
            }
        }

        func transcribe(
            installed: CohereNanoModelStore.Installed,
            audioURL: URL,
            languageTokenID: Int32,
            transcriptMode: CohereNanoTranscriptMode
        ) async throws -> String {
            evictionTask?.cancel()
            evictionTask = nil
            activeTranscribeCount += 1
            coordinator.beginInference(for: .cohereBatch)
            defer {
                activeTranscribeCount = max(0, activeTranscribeCount - 1)
                coordinator.endInference(for: .cohereBatch)
                if cachedRuntime != nil && activeTranscribeCount == 0 {
                    scheduleEviction()
                }
            }
            try Task.checkCancellation()

            let runtime = try await ensureLoaded(installed: installed)
            try Task.checkCancellation()
            let text = try runtime.transcribe(
                audioURL: audioURL,
                languageTokenID: languageTokenID,
                transcriptMode: transcriptMode
            )
            return text
        }

        private func ensureLoaded(
            installed: CohereNanoModelStore.Installed
        ) async throws -> CohereNanoRuntime {
            if let existing = cachedRuntime, cachedInstalled == installed {
                return existing
            }
            if let active = inFlightLoad, active.installed == installed, active.epoch == evictionEpoch {
                let loaded = try await active.task.value
                guard evictionEpoch == active.epoch else {
                    throw CohereNanoRuntimeError.lowMemoryHeadroom
                }
                return loaded
            }
            if let active = inFlightLoad {
                evictionEpoch &+= 1
                inFlightLoad = nil
                active.task.cancel()
            }

            let startEpoch = evictionEpoch
            let loadID = UUID()
            let coordinatorRef = coordinator
            let loadTask = Task<CohereNanoRuntime, Error> { [weak self] in
                let loaded = try await coordinatorRef.withSerializedLoad {
                    try CohereNanoRuntime(installed: installed)
                }
                guard let self else { throw CancellationError() }
                let committed = await self.commitLoaded(loaded, installed: installed, loadID: loadID, startEpoch: startEpoch)
                guard committed else {
                    throw CohereNanoRuntimeError.lowMemoryHeadroom
                }
                return loaded
            }
            inFlightLoad = InFlightBatchLoad(id: loadID, installed: installed, epoch: startEpoch, task: loadTask)
            do {
                let loaded = try await loadTask.value
                clearInFlightIfMatching(loadID)
                return loaded
            } catch {
                clearInFlightIfMatching(loadID)
                throw error
            }
        }

        private func commitLoaded(
            _ loaded: CohereNanoRuntime,
            installed: CohereNanoModelStore.Installed,
            loadID: UUID,
            startEpoch: UInt64
        ) -> Bool {
            guard inFlightLoad?.id == loadID, evictionEpoch == startEpoch else {
                return false
            }
            cachedInstalled = installed
            cachedRuntime = loaded
            coordinator.setResident(true, for: .cohereBatch)
            return true
        }

        private func clearInFlightIfMatching(_ loadID: UUID) {
            if inFlightLoad?.id == loadID {
                inFlightLoad = nil
            }
        }

        func evictNow() {
            generation &+= 1
            evictionEpoch &+= 1
            evictionTask?.cancel()
            evictionTask = nil
            if let active = inFlightLoad {
                inFlightLoad = nil
                active.task.cancel()
            }
            let dropped = cachedRuntime
            cachedRuntime = nil
            cachedInstalled = nil
            coordinator.setResident(false, for: .cohereBatch)
            if let dropped {
                Task.detached(priority: .utility) { _ = dropped }
            }
        }

        func evictIfOwnerMatches(
            expectedEpoch: UInt64,
            coordinator: OnDeviceModelCoordinator
        ) {
            guard coordinator.isCurrentOwnerEpoch(expectedEpoch),
                  activeTranscribeCount == 0,
                  inFlightLoad == nil,
                  cachedRuntime != nil else {
                return
            }
            if coordinator.isLoadInFlight {
                scheduleOwnerGuardedEvictionRetry(expectedEpoch: expectedEpoch, coordinator: coordinator)
                return
            }
            evictNow()
        }

        @discardableResult
        func evictIfIdleForPeer() -> Bool {
            guard activeTranscribeCount == 0, inFlightLoad == nil, cachedRuntime != nil else { return false }
            evictNow()
            return true
        }

        private func scheduleOwnerGuardedEvictionRetry(
            expectedEpoch: UInt64,
            coordinator: OnDeviceModelCoordinator
        ) {
            generation &+= 1
            let expectedGen = generation
            evictionTask?.cancel()
            evictionTask = Task { [weak self] in
                try? await Task.sleep(for: Self.deferredIdleRetryDelay)
                guard !Task.isCancelled, let self else { return }
                await self.evictIfOwnerMatchesAfterDelay(
                    expectedGeneration: expectedGen,
                    expectedEpoch: expectedEpoch,
                    coordinator: coordinator
                )
            }
        }

        private func evictIfOwnerMatchesAfterDelay(
            expectedGeneration: UInt64,
            expectedEpoch: UInt64,
            coordinator: OnDeviceModelCoordinator
        ) {
            guard generation == expectedGeneration else { return }
            evictIfOwnerMatches(expectedEpoch: expectedEpoch, coordinator: coordinator)
        }

        private func scheduleEviction(delay: Duration? = nil) {
            generation &+= 1
            let expectedGen = generation
            let waitDuration = delay ?? Self.idleTTL
            evictionTask?.cancel()
            evictionTask = Task { [weak self] in
                try? await Task.sleep(for: waitDuration)
                guard !Task.isCancelled, let self else { return }
                await self.evictIfIdle(expectedGeneration: expectedGen)
            }
        }

        private func evictIfIdle(expectedGeneration: UInt64) {
            guard generation == expectedGeneration, activeTranscribeCount == 0, inFlightLoad == nil else { return }
            if coordinator.isLoadInFlight {
                scheduleEviction(delay: Self.deferredIdleRetryDelay)
                return
            }
            evictionEpoch &+= 1
            let dropped = cachedRuntime
            cachedRuntime = nil
            cachedInstalled = nil
            evictionTask = nil
            coordinator.setResident(false, for: .cohereBatch)
            if let dropped {
                Task.detached(priority: .utility) { _ = dropped }
            }
        }
    }

    private static func defaultLocalTranscribe(wavURL: URL, config: DictationConfig) async throws -> LocalTranscriptionOutput {
        let languageCode = DictationLanguage.resolved(from: config.language).rawValue
        switch config.transcriptionEngine {
        case .cohereNano:
            guard let installed = CohereNanoModelStore.installed() else {
                throw CohereNanoRuntimeError.modelNotInstalled
            }
            let tokenID = CohereNanoModelStore.tokenID(for: languageCode)
            let transcriptMode = CohereNanoTranscriptMode.recommended(for: config)
            let work = Task.detached(priority: .userInitiated) {
                try await CohereNanoBatchRuntimeCache.shared.transcribe(
                    installed: installed,
                    audioURL: wavURL,
                    languageTokenID: tokenID,
                    transcriptMode: transcriptMode
                )
            }
            let text = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            return LocalTranscriptionOutput(
                text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                engine: .cohereNano
            )

        case .appleSpeech:
            try Task.checkCancellation()
            let vocabTerms = config.effectiveVocabulary.keys.sorted()
            let text = try await AppleOnDeviceTranscriber.transcribe(
                wavURL: wavURL,
                languageCode: languageCode,
                vocabularyTerms: vocabTerms
            )
            return LocalTranscriptionOutput(text: text, engine: .appleSpeech)
        }
    }

    private func validateAudibleWAV(at wavURL: URL) throws {
        let energy: AudioEnergyMetrics
        do {
            energy = try AudioWAVWriter.analyzeEnergy(at: wavURL)
        } catch {
            throw DictationPipelineError.emptyAudio
        }
        guard energy.sampleCount > 0 else {
            throw DictationPipelineError.emptyAudio
        }
        guard energy.hasAudibleAudio else {
            Self.logger.notice(
                "validateAudibleWAV rejected clip: samples=\(energy.sampleCount, privacy: .public) peak=\(energy.peak, format: .fixed(precision: 5), privacy: .public) maxRMS=\(energy.maxWindowRMS, format: .fixed(precision: 5), privacy: .public)"
            )
            throw DictationPipelineError.emptyTranscript
        }
    }

    private func millisecondsElapsed(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: ContinuousClock.now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds) / 1e18
        return max(0, Int(((seconds + attoseconds) * 1000).rounded()))
    }
}
