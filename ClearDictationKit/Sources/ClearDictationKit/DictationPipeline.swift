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
    public typealias PrivateCloudCleaner = @Sendable (String, DictationConfig) async throws -> String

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
        case .appleIntelligence:
            let cleaned = try await AppleOnDeviceCleaner.clean(
                trimmedTranscript,
                config: config,
                cursorContext: cursorContext
            )
            return (text: cleaned, cachedTokens: nil)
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
        privateCloudCleaner: PrivateCloudCleaner? = nil
    ) async throws -> DictationResult {
        // Local PCM16 energy gate before invoking on-device STT.
        try validateAudibleWAV(at: wavURL)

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
                        localCleaner: localCleaner
                    )
                }
                switch ApplePrivateCloudCleaner.availability() {
                case .deviceNotEligible, .requiresIOS27, .quotaLimitReached:
                    return try await offlineCleanupFallback(
                        rawTranscript: trimmedRaw,
                        config: config,
                        cursorContext: cursorContext,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        onStage: onStage,
                        localCleaner: localCleaner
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
                            localCleaner: localCleaner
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
                if let privateCloudCleaner {
                    cleanedText = try await privateCloudCleaner(trimmedRaw, config)
                    cachedTokens = nil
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
                } else {
                    let pccResult = try await ApplePrivateCloudCleaner.cleanWithUsage(
                        trimmedRaw,
                        config: config,
                        cursorContext: cursorContext
                    )
                    cleanedText = pccResult.text
                    cachedTokens = pccResult.cachedTokens
                }
                let finalCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !finalCleaned.isEmpty else {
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
                        localCleaner: localCleaner
                    )
                }
                let cleanupMs = millisecondsElapsed(since: cleanupStart)
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: finalCleaned,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: cleanupMs,
                    cachedInputTokens: cachedTokens,
                    usedOfflineFallback: false
                )
            } catch is ApplePrivateCloudCleanupError {
                // Any Private Cloud unavailability (ineligible device, Apple Intelligence off,
                // quota reached, offline, or transient error) falls back cleanly instead of
                // discarding the user's dictated speech.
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
                    localCleaner: localCleaner
                )
            }

        case .appleIntelligence:
            if localCleaner == nil, !AppleOnDeviceCleaner.availability().isAvailable {
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: trimmedRaw,
                    transcriptionEngine: actualEngine,
                    transcriptionMs: transcriptionMs,
                    cleanupMs: 0,
                    cachedInputTokens: nil,
                    usedOfflineFallback: true
                )
            }
            onStage?(.cleaningUp)
            let cleanupStart = ContinuousClock.now
            do {
                let cleanedText: String
                if let localCleaner {
                    cleanedText = try await localCleaner(trimmedRaw, config)
                } else {
                    cleanedText = try await AppleOnDeviceCleaner.clean(
                        trimmedRaw,
                        config: config,
                        cursorContext: cursorContext
                    )
                }
                let finalCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanupMs = millisecondsElapsed(since: cleanupStart)
                return DictationResult(
                    rawTranscript: trimmedRaw,
                    cleanedText: finalCleaned.isEmpty ? trimmedRaw : finalCleaned,
                    transcriptionEngine: actualEngine,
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
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: millisecondsElapsed(since: cleanupStart),
                        cachedInputTokens: nil,
                        usedOfflineFallback: true
                    )
                case .unavailable:
                    // Non-Apple-Intelligence hardware, Apple Intelligence off, or model downloading:
                    // keep dictation working seamlessly with the raw local transcript.
                    return DictationResult(
                        rawTranscript: trimmedRaw,
                        cleanedText: trimmedRaw,
                        transcriptionEngine: actualEngine,
                        transcriptionMs: transcriptionMs,
                        cleanupMs: 0,
                        cachedInputTokens: nil,
                        usedOfflineFallback: true
                    )
                }
            }

        case .off:
            return DictationResult(
                rawTranscript: trimmedRaw,
                cleanedText: trimmedRaw,
                transcriptionEngine: actualEngine,
                transcriptionMs: transcriptionMs,
                cleanupMs: 0,
                cachedInputTokens: nil,
                usedOfflineFallback: false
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
        localCleaner: LocalCleaner?
    ) async throws -> DictationResult {
        try Task.checkCancellation()

        if config.fallbackToAppleOnDeviceCleanup {
            let cleanerClosure: LocalCleaner?
            if let localCleaner {
                cleanerClosure = localCleaner
            } else if AppleOnDeviceCleaner.availability().isAvailable {
                cleanerClosure = { transcript, cfg in
                    try await AppleOnDeviceCleaner.clean(transcript, config: cfg, cursorContext: cursorContext)
                }
            } else {
                cleanerClosure = nil
            }

            if let cleanerClosure {
                onStage?(.cleaningUp)
                let cleanupStart = ContinuousClock.now
                do {
                    let cleaned = try await cleanerClosure(rawTranscript, config)
                    let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return DictationResult(
                            rawTranscript: rawTranscript,
                            cleanedText: trimmed,
                            transcriptionEngine: transcriptionEngine,
                            transcriptionMs: transcriptionMs,
                            cleanupMs: millisecondsElapsed(since: cleanupStart),
                            cachedInputTokens: nil,
                            usedOfflineFallback: true
                        )
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall through to raw local transcript.
                }
            }
        }

        try Task.checkCancellation()
        return DictationResult(
            rawTranscript: rawTranscript,
            cleanedText: rawTranscript,
            transcriptionEngine: transcriptionEngine,
            transcriptionMs: transcriptionMs,
            cleanupMs: 0,
            cachedInputTokens: nil,
            usedOfflineFallback: true
        )
    }

    private static func defaultLocalTranscribe(wavURL: URL, config: DictationConfig) async throws -> LocalTranscriptionOutput {
        let languageCode = DictationLanguage.resolved(from: config.language).rawValue
        if config.transcriptionEngine == .cohereNano,
           let installed = CohereNanoModelStore.installed() {
            let tokenID = CohereNanoModelStore.tokenID(for: languageCode)
            let transcriptMode = CohereNanoTranscriptMode.recommended(for: config)
            let work = Task.detached(priority: .userInitiated) {
                let runtime = try CohereNanoRuntime(installed: installed)
                return try runtime.transcribe(
                    audioURL: wavURL,
                    languageTokenID: tokenID,
                    transcriptMode: transcriptMode
                )
            }
            do {
                let text = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return LocalTranscriptionOutput(text: trimmed, engine: .cohereNano)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to Apple Speech if Cohere Nano fails outside the keyboard runner.
            }
        }

        try Task.checkCancellation()
        let vocabTerms = config.effectiveVocabulary.keys.sorted()
        let text = try await AppleOnDeviceTranscriber.transcribe(
            wavURL: wavURL,
            languageCode: languageCode,
            vocabularyTerms: vocabTerms
        )
        return LocalTranscriptionOutput(text: text, engine: .appleSpeech)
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
