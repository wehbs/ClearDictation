// Adapted from Hex (https://github.com/anomalyco/hex)
// Copyright (c) 2026 Christopher Langton — MIT License.
// See THIRD_PARTY_NOTICES.md for full license terms.

import AVFAudio
import Foundation
import os
#if canImport(Speech)
import Speech
#endif

public enum AppleOnDeviceTranscriberError: LocalizedError, Equatable, Sendable {
    case unavailableOnPlatform
    case unsupportedLanguage(String)
    case assetInstallFailed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .unavailableOnPlatform:
            #if os(macOS)
            "On-device Apple Speech requires macOS 26 or later."
            #else
            "On-device Apple Speech requires iOS 26 or later."
            #endif
        case .unsupportedLanguage(let language):
            "Apple Speech does not support '\(language)' on this device."
        case .assetInstallFailed(let detail):
            "Could not prepare Apple Speech asset: \(detail)"
        case .timedOut:
            "On-device speech transcription timed out. Please try again."
        }
    }
}

public enum AppleSpeechAssetState: Equatable, Sendable {
    case installed
    case notInstalled
    case downloading
    case unsupported
}

/// On-device iOS 26+ `SpeechAnalyzer` transcriber (`SpeechTranscriber` with `DictationTranscriber`
/// fallback), supporting custom vocabulary hints via `AnalysisContext.contextualStrings`.
public enum AppleOnDeviceTranscriber {
    public static func assetStatus(languageCode: String) async -> AppleSpeechAssetState {
        #if canImport(Speech)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            return await assetStatusIOS26(languageCode: languageCode)
        }
        #else
        if #available(macOS 26.0, *) {
            return await assetStatusIOS26(languageCode: languageCode)
        }
        #endif
        #endif
        return .unsupported
    }

    public static func transcribe(
        wavURL: URL,
        languageCode: String,
        vocabularyTerms: [String] = []
    ) async throws -> String {
        #if canImport(Speech)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            return try await transcribeIOS26(
                wavURL: wavURL,
                languageCode: languageCode,
                vocabularyTerms: vocabularyTerms
            )
        }
        #else
        if #available(macOS 26.0, *) {
            return try await transcribeIOS26(
                wavURL: wavURL,
                languageCode: languageCode,
                vocabularyTerms: vocabularyTerms
            )
        }
        #endif
        #endif
        throw AppleOnDeviceTranscriberError.unavailableOnPlatform
    }

    public static func prepareAssets(languageCode: String) async throws {
        #if canImport(Speech)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            let module = try await resolveModule(languageCode: languageCode)
            try await ensureAssetsInstalled(for: module)
            return
        }
        #else
        if #available(macOS 26.0, *) {
            let module = try await resolveModule(languageCode: languageCode)
            try await ensureAssetsInstalled(for: module)
            return
        }
        #endif
        #endif
        throw AppleOnDeviceTranscriberError.unavailableOnPlatform
    }

    /// Releases any retained Apple Speech models (useful on memory warnings inside keyboard extensions).
    public static func releaseRetainedModels() async {
        #if canImport(Speech)
        if #available(iOS 26.0, macOS 26.0, *) {
            await SpeechModels.endRetention()
        }
        #endif
    }

    /// Starts a live-streaming `SpeechAnalyzer` session that ingests 16-bit mono PCM chunks while
    /// the user is speaking so post-Done transcription only finalizes the last few hundred milliseconds.
    public static func makeLiveSession(
        languageCode: String,
        vocabularyTerms: [String] = []
    ) -> AppleSpeechLiveSession? {
        #if canImport(Speech)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            return AppleSpeechLiveSession(languageCode: languageCode, vocabularyTerms: vocabularyTerms)
        }
        #else
        if #available(macOS 26.0, *) {
            return AppleSpeechLiveSession(languageCode: languageCode, vocabularyTerms: vocabularyTerms)
        }
        #endif
        #endif
        return nil
    }

    #if canImport(Speech)
    @available(iOS 26.0, macOS 26.0, *)
    enum ResolvedModule {
        case speech(SpeechTranscriber, Locale)
        case dictation(DictationTranscriber, Locale)

        var speechModule: any SpeechModule {
            switch self {
            case .speech(let transcriber, _): transcriber
            case .dictation(let transcriber, _): transcriber
            }
        }

        var locale: Locale {
            switch self {
            case .speech(_, let locale), .dictation(_, let locale): locale
            }
        }

        func collectFinalText() async throws -> String {
            var segments: [String] = []
            switch self {
            case .speech(let transcriber, _):
                for try await result in transcriber.results where result.isFinal {
                    segments.append(String(result.text.characters))
                }
            case .dictation(let transcriber, _):
                for try await result in transcriber.results where result.isFinal {
                    segments.append(String(result.text.characters))
                }
            }
            return AppleOnDeviceTranscriber.joinFinalSegments(segments)
        }
    }

    static func joinFinalSegments(_ segments: [String]) -> String {
        var result = ""
        for segment in segments where !segment.isEmpty {
            if let prev = result.last,
               let next = segment.first,
               !prev.isWhitespace,
               !next.isWhitespace,
               !",.!?;:)'\"”’".contains(next) {
                result.append(" ")
            }
            result.append(segment)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @available(iOS 26.0, macOS 26.0, *)
    static func resolveModule(languageCode: String) async throws -> ResolvedModule {
        let trimmed = languageCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateIdentifiers: [String] = {
            if trimmed.isEmpty || trimmed.lowercased() == "auto" {
                return Locale.preferredLanguages + [Locale.current.identifier, "en-US"]
            }

            let baseLang = Locale(identifier: trimmed).language.languageCode?.identifier.lowercased()
                ?? trimmed.lowercased()
            let matchingPreferred = Locale.preferredLanguages.filter { id in
                Locale(identifier: id).language.languageCode?.identifier.lowercased() == baseLang
            }

            var candidates: [String] = []
            // Prefer user's matching regional locale (e.g. en-GB / es-MX) before generic defaults,
            // and never silently fall back to a different language when an explicit code was requested.
            if trimmed.contains("-") || trimmed.contains("_") {
                candidates.append(trimmed)
            }
            candidates.append(contentsOf: matchingPreferred)
            switch baseLang {
            case "en":
                candidates.append(contentsOf: ["en-US", "en"])
            case "es":
                candidates.append(contentsOf: ["es-US", "es-ES", "es-MX", "es"])
            default:
                candidates.append(trimmed)
            }

            var seen = Set<String>()
            return candidates.filter { seen.insert($0).inserted }
        }()

        for id in candidateIdentifiers {
            let locale = Locale(identifier: id)
            if SpeechTranscriber.isAvailable,
               let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
                return .speech(SpeechTranscriber(locale: supported, preset: .transcription), supported)
            }
            if let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
                return .dictation(DictationTranscriber(locale: supported, preset: .longDictation), supported)
            }
        }
        throw AppleOnDeviceTranscriberError.unsupportedLanguage(trimmed.isEmpty ? Locale.current.identifier : trimmed)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func assetStatusIOS26(languageCode: String) async -> AppleSpeechAssetState {
        guard let resolved = try? await resolveModule(languageCode: languageCode) else {
            return .unsupported
        }
        let status = await AssetInventory.status(forModules: [resolved.speechModule])
        switch status {
        case .installed:
            return .installed
        case .downloading:
            return .downloading
        case .supported:
            return .notInstalled
        case .unsupported:
            return .unsupported
        @unknown default:
            return .notInstalled
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    static func ensureAssetsInstalled(for resolved: ResolvedModule) async throws {
        let status = await AssetInventory.status(forModules: [resolved.speechModule])
        switch status {
        case .installed:
            await reserveLocaleBestEffort(resolved.locale)
            return
        case .unsupported:
            throw AppleOnDeviceTranscriberError.unsupportedLanguage(resolved.locale.identifier)
        case .supported, .downloading:
            break
        @unknown default:
            break
        }

        await reserveLocaleBestEffort(resolved.locale)
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [resolved.speechModule]) {
                try await request.downloadAndInstall()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AppleOnDeviceTranscriberError.assetInstallFailed(error.localizedDescription)
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func reserveLocaleBestEffort(_ locale: Locale) async {
        let key = locale.identifier(.bcp47)
        var reserved = await AssetInventory.reservedLocales
        guard !reserved.contains(where: { $0.identifier(.bcp47) == key }) else { return }
        let limit = AssetInventory.maximumReservedLocales
        while reserved.count >= max(1, limit), let oldest = reserved.first {
            reserved.removeFirst()
            _ = await AssetInventory.release(reservedLocale: oldest)
        }
        _ = try? await AssetInventory.reserve(locale: locale)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func transcribeIOS26(
        wavURL: URL,
        languageCode: String,
        vocabularyTerms: [String]
    ) async throws -> String {
        let resolved = try await resolveModule(languageCode: languageCode)
        try await ensureAssetsInstalled(for: resolved)

        let analyzer = SpeechAnalyzer(
            modules: [resolved.speechModule],
            options: SpeechAnalyzer.Options(
                priority: .userInitiated,
                modelRetention: .lingering
            )
        )

        let cleanTerms = sanitizeVocabularyTerms(vocabularyTerms)
        if !cleanTerms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = cleanTerms
            try? await analyzer.setContext(context)
        }

        let audioFile = try AVAudioFile(forReading: wavURL)
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    async let transcript = resolved.collectFinalText()
                    try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
                    return try await transcript
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(20))
                    await analyzer.cancelAndFinishNow()
                    throw AppleOnDeviceTranscriberError.timedOut
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else {
                    await analyzer.cancelAndFinishNow()
                    throw AppleOnDeviceTranscriberError.timedOut
                }
                return first
            }
        } onCancel: {
            Task {
                await analyzer.cancelAndFinishNow()
            }
        }
    }

    static func sanitizeVocabularyTerms(_ vocabularyTerms: [String]) -> [String] {
        Array(
            vocabularyTerms
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 2 && $0.count <= 64 }
                .prefix(100)
        )
    }
    #endif
}

// MARK: - PCM Buffer & Format Conversion Helpers

enum AppleSpeechPCMBufferBuilder {
    static let defaultSampleRate: Double = 16_000

    static func makeDefault16kInt16Format() -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: defaultSampleRate,
            channels: 1,
            interleaved: true
        )
    }

    /// Creates a mono `Int16` `AVAudioPCMBuffer` from raw little-endian 16-bit PCM bytes.
    static func makePCM16Buffer(from pcm16Data: Data, sampleRate: Double) -> AVAudioPCMBuffer? {
        let frameCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard frameCount > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: true
        ) else {
            return nil
        }
        return makeMonoInt16Buffer(from: pcm16Data, frameCount: frameCount, format: format)
    }

    /// Converts raw little-endian 16-bit mono PCM bytes into an `AVAudioPCMBuffer` matching `targetFormat`,
    /// reusing a cached `AVAudioConverter` across streaming chunks to preserve resampler filter state.
    static func makeConvertedBuffer(
        from pcm16Data: Data,
        sampleRate: Double,
        targetFormat: AVAudioFormat,
        cachedConverter: inout AVAudioConverter?,
        cachedSourceRate: inout Double
    ) -> AVAudioPCMBuffer? {
        let frameCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard frameCount > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }

        // Zero-conversion fast path when the analyzer natively accepts mono Int16 at the capture rate.
        if targetFormat.channelCount == 1,
           targetFormat.commonFormat == .pcmFormatInt16,
           abs(targetFormat.sampleRate - sampleRate) < 1.0 {
            return makeMonoInt16Buffer(from: pcm16Data, frameCount: frameCount, format: targetFormat)
        }

        guard let sourceBuffer = makePCM16Buffer(from: pcm16Data, sampleRate: sampleRate) else {
            return nil
        }

        if cachedConverter == nil || abs(cachedSourceRate - sampleRate) >= 1.0 {
            guard let newConverter = AVAudioConverter(from: sourceBuffer.format, to: targetFormat) else {
                return nil
            }
            cachedConverter = newConverter
            cachedSourceRate = sampleRate
        }
        guard let converter = cachedConverter else { return nil }

        let ratio = targetFormat.sampleRate / sampleRate
        let outputCapacity = max(1, AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 16)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return nil
        }

        var providedInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if providedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            providedInput = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        guard status != .error, conversionError == nil, outputBuffer.frameLength > 0 else {
            return nil
        }
        return outputBuffer
    }

    private static func makeMonoInt16Buffer(
        from pcm16Data: Data,
        frameCount: Int,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let dst = buffer.int16ChannelData?[0] else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        pcm16Data.withUnsafeBytes { raw in
            guard let src = raw.baseAddress else { return }
            memcpy(dst, src, frameCount * MemoryLayout<Int16>.size)
        }
        return buffer
    }
}

// MARK: - Live-Streaming Apple Speech Session

/// Streams live 16-bit mono PCM chunks directly into iOS 26+ `SpeechAnalyzer` while the user is
/// speaking so post-Done latency is reduced to finalizing only the trailing audio window.
public final class AppleSpeechLiveSession: Sendable {
    private struct PCMChunk: Sendable {
        let data: Data
        let sampleRate: Double
    }

    #if canImport(Speech)
    private struct State: Sendable {
        var closed = false
        var failed = false
        var analyzerBox: (any Sendable)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let chunkContinuation: AsyncStream<PCMChunk>.Continuation
    private let workerTask: Task<String, Error>

    @available(iOS 26.0, macOS 26.0, *)
    init(languageCode: String, vocabularyTerms: [String]) {
        let (chunkStream, continuation) = AsyncStream<PCMChunk>.makeStream()
        self.chunkContinuation = continuation

        let stateLock = self.state
        self.workerTask = Task.detached(priority: .userInitiated) {
            var activeAnalyzer: SpeechAnalyzer?
            var transcriptTask: Task<String, Error>?
            defer {
                stateLock.withLock { $0.analyzerBox = nil }
            }
            do {
                try Task.checkCancellation()
                let resolved = try await AppleOnDeviceTranscriber.resolveModule(languageCode: languageCode)
                try await AppleOnDeviceTranscriber.ensureAssetsInstalled(for: resolved)
                try Task.checkCancellation()

                let analyzer = SpeechAnalyzer(
                    modules: [resolved.speechModule],
                    options: SpeechAnalyzer.Options(
                        priority: .userInitiated,
                        modelRetention: .lingering
                    )
                )
                activeAnalyzer = analyzer
                let alreadyCancelled = stateLock.withLock { state -> Bool in
                    state.analyzerBox = analyzer
                    return state.closed && Task.isCancelled
                }
                if alreadyCancelled {
                    await analyzer.cancelAndFinishNow()
                    throw CancellationError()
                }

                let cleanTerms = AppleOnDeviceTranscriber.sanitizeVocabularyTerms(vocabularyTerms)
                if !cleanTerms.isEmpty {
                    let context = AnalysisContext()
                    context.contextualStrings[.general] = cleanTerms
                    try? await analyzer.setContext(context)
                }

                let defaultFormat = AppleSpeechPCMBufferBuilder.makeDefault16kInt16Format()
                let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                    compatibleWith: [resolved.speechModule],
                    considering: defaultFormat
                ) ?? defaultFormat

                guard let targetFormat else {
                    await analyzer.cancelAndFinishNow()
                    throw AppleOnDeviceTranscriberError.assetInstallFailed("No compatible audio format for Apple Speech.")
                }

                let (analyzerStream, analyzerContinuation) = AsyncStream<AnalyzerInput>.makeStream()
                let collector = Task {
                    try await resolved.collectFinalText()
                }
                transcriptTask = collector

                try await analyzer.start(inputSequence: analyzerStream)

                var converter: AVAudioConverter?
                var converterSourceRate: Double = 0
                var yieldedBuffers = 0

                for await chunk in chunkStream {
                    if Task.isCancelled {
                        break
                    }
                    if let buffer = AppleSpeechPCMBufferBuilder.makeConvertedBuffer(
                        from: chunk.data,
                        sampleRate: chunk.sampleRate,
                        targetFormat: targetFormat,
                        cachedConverter: &converter,
                        cachedSourceRate: &converterSourceRate
                    ) {
                        analyzerContinuation.yield(AnalyzerInput(buffer: buffer))
                        yieldedBuffers += 1
                    }
                }

                analyzerContinuation.finish()

                if Task.isCancelled {
                    collector.cancel()
                    await analyzer.cancelAndFinishNow()
                    throw CancellationError()
                }

                guard yieldedBuffers > 0 else {
                    collector.cancel()
                    await analyzer.cancelAndFinishNow()
                    return ""
                }

                try await analyzer.finalizeAndFinishThroughEndOfInput()
                return try await collector.value
            } catch {
                stateLock.withLock { $0.failed = true }
                transcriptTask?.cancel()
                if let activeAnalyzer {
                    await activeAnalyzer.cancelAndFinishNow()
                }
                throw error
            }
        }
    }

    deinit {
        cancel()
    }

    /// Enqueues a captured 16-bit mono PCM chunk for immediate background transcription.
    /// Non-blocking and safe to call directly from `@MainActor` capture callbacks.
    public func append(pcm16Data: Data, sampleRate: Double) {
        guard !pcm16Data.isEmpty else { return }
        let shouldYield = state.withLock { !$0.closed && !$0.failed }
        guard shouldYield else { return }
        chunkContinuation.yield(PCMChunk(data: pcm16Data, sampleRate: sampleRate))
    }

    /// Closes the audio stream, finalizes any remaining buffered speech, and returns the transcript.
    public func finish(timeoutSeconds: Double = 15) async throws -> String {
        state.withLock { $0.closed = true }
        chunkContinuation.finish()

        let task = workerTask
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await task.value
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeoutSeconds))
                    throw AppleOnDeviceTranscriberError.timedOut
                }
                defer { group.cancelAll() }
                do {
                    guard let result = try await group.next() else {
                        self.cancel()
                        throw AppleOnDeviceTranscriberError.timedOut
                    }
                    return result
                } catch {
                    self.cancel()
                    throw error
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// Immediately aborts live streaming transcription and releases `SpeechAnalyzer` resources.
    public func cancel() {
        let analyzerToCancel: (any Sendable)? = state.withLock { state in
            state.closed = true
            let box = state.analyzerBox
            state.analyzerBox = nil
            return box
        }
        chunkContinuation.finish()
        workerTask.cancel()
        if #available(iOS 26.0, macOS 26.0, *), let analyzer = analyzerToCancel as? SpeechAnalyzer {
            Task.detached(priority: .utility) {
                await analyzer.cancelAndFinishNow()
            }
        }
    }
    #else
    public func append(pcm16Data: Data, sampleRate: Double) {}
    public func finish(timeoutSeconds: Double = 15) async throws -> String {
        throw AppleOnDeviceTranscriberError.unavailableOnPlatform
    }
    public func cancel() {}
    #endif
}
