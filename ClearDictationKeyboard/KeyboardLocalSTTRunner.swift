import ClearDictationKit
import CoreML
import Foundation
import os

/// Non-blocking on-device transcription coordinator inside `ClearDictationKeyboard`.
///
/// Key invariants:
/// - Cold Core ML / Neural Engine loading NEVER blocks `transcribe(...)`.
/// - Loading is gated to `limit >= 131 MB` and `available >= 58 MB` + Neural Engine verification
///   so Cohere Nano never triggers Jetsam OOM kills inside constrained host keyboards.
/// - `loadGuard.beginLoad()` is always paired with `defer { loadGuard.finishLoad(...) }` inside
///   the load task so cancellation or early exit never leaks a false-positive crash flag.
/// - Clips longer than 35 s or running under tight memory route smoothly to streaming Apple Speech.
@MainActor
final class KeyboardLocalSTTRunner {
    static let shared = KeyboardLocalSTTRunner()

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "LocalSTT")
    private static let reloadCooldownAfterMemoryWarning: TimeInterval = 300

    private struct LiveChunkSession {
        let generation: UInt64
        let config: DictationConfig
        let languageTokenID: Int32
        var chunker = CohereNanoLiveChunker()
        var inFlightTask: Task<[String], Error>?
        var emittedAnyChunk = false
        var failed = false
    }

    private let loadGuard = CohereNanoLoadGuard()
    private var notedLaunch = false
    private var loadGeneration: UInt64 = 0
    private var liveSessionGeneration: UInt64 = 0
    private var cachedRuntime: CohereNanoRuntime?
    private var setAsideInProcess = false
    private var loadTask: Task<Void, Never>?
    private var lastLoadWorkTask: Task<Void, Never>?
    private let dismissedLoadGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var liveSession: LiveChunkSession?
    private var liveAppleSpeechSession: AppleSpeechLiveSession?
    private var liveAppleSpeechLanguage: String?
    private var lastRuntimeWorkTask: Task<Void, Never>?
    private var isTranscribing = false
    private var releaseAfterTranscription = false
    private var lastMemoryWarningAt: Date?

    func warmUpIfNeeded(for engine: TranscriptionEngine) {
        noteLaunchOnce()
        guard engine == .cohereNano else {
            cancelLoadAndRelease()
            return
        }
        guard cachedRuntime == nil, loadTask == nil, !setAsideInProcess else { return }

        guard CohereNanoModelStore.isKeyboardEligible(),
              !loadGuard.lastLoadWasInterrupted else {
            return
        }

        if let warnedAt = lastMemoryWarningAt,
           Date().timeIntervalSince(warnedAt) < Self.reloadCooldownAfterMemoryWarning {
            return
        }

        let memory = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        guard CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: memory) else {
            let msg = "Low headroom (\(memory.available >> 20) MB free / \(memory.limit >> 20) MB limit)"
            loadGuard.recordDiagnostic(msg)
            Self.logger.notice("cohere-nano: skipping load (short of memory: avail=\(memory.available >> 20, privacy: .public)MB limit=\(memory.limit >> 20, privacy: .public)MB)")
            return
        }

        guard Self.hasNeuralEngine else {
            setAsideInProcess = true
            Self.logger.notice("cohere-nano: no Neural Engine available; using Apple Speech")
            return
        }

        loadGeneration &+= 1
        let activeGen = loadGeneration
        let startedAt = Date()
        let guardCopy = loadGuard

        let priorLoadWork = lastLoadWorkTask
        let dismissedGenBox = dismissedLoadGeneration

        enum LoadOutcome: Sendable {
            case notInstalled
            case lowMemory
            case notOnNeuralEngine
            case loaded(CohereNanoRuntime)
        }

        let work = Task.detached(priority: .utility) { () async throws -> LoadOutcome in
            // Serialize Core ML loads so a cancelled prior load exits before another 418 MB load starts.
            await priorLoadWork?.value
            try Task.checkCancellation()
            guard let installed = CohereNanoModelStore.installed() else { return .notInstalled }

            let preMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
            guard CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: preMem) else {
                guardCopy.recordDiagnostic("Low headroom (\(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)")
                return .lowMemory
            }

            // Atomically verify the keyboard has not dismissed before arming LoadGuard so
            // `handleDisappear()` cannot interleave `markCleanDismissal()` ahead of `beginLoad()`.
            let armedLoad = dismissedGenBox.withLock { dismissedGen -> Bool in
                guard dismissedGen < activeGen else { return false }
                guardCopy.recordDiagnostic("Loading (\(preMem.footprint >> 20) MB used, \(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)")
                guardCopy.beginLoad()
                return true
            }
            guard armedLoad else {
                throw CancellationError()
            }
            var finishedOK = false
            defer { guardCopy.finishLoad(succeeded: finishedOK) }

            let neuralBefore = preMem.neural
            var runtime: CohereNanoRuntime? = try CohereNanoRuntime(installed: installed)
            try Task.checkCancellation()
            let after = CohereNanoModelStore.KeyboardMemorySnapshot.current()

            let onEngine: Bool
            if after.neural >= neuralBefore,
               after.neural - neuralBefore >= CohereNanoModelStore.minimumNeuralEngineLedgerDelta {
                CohereNanoModelStore.markANEPlanVerified()
                onEngine = true
            } else if after.neural == 0 {
                if CohereNanoModelStore.isANEPlanVerified() {
                    // Already verified on Neural Engine in the companion app; avoid unloading and double-loading in keyboard.
                    try Task.checkCancellation()
                    onEngine = true
                } else {
                    // Release before inspecting MLComputePlan so encoder weights are never resident twice.
                    runtime = nil
                    if await Self.plansNeuralEngine(installed.encoder) {
                        try Task.checkCancellation()
                        CohereNanoModelStore.markANEPlanVerified()
                        runtime = try CohereNanoRuntime(installed: installed)
                        try Task.checkCancellation()
                        onEngine = true
                    } else {
                        try Task.checkCancellation()
                        onEngine = false
                    }
                }
            } else {
                onEngine = false
            }

            guard onEngine, let readyRuntime = runtime else {
                runtime = nil
                guardCopy.recordDiagnostic("Did not land on Neural Engine (neural=\(after.neural >> 20) MB)")
                return .notOnNeuralEngine
            }
            finishedOK = true
            guardCopy.recordDiagnostic("Ready (\(after.footprint >> 20) MB used, \(after.available >> 20) MB free, \(after.neural >> 20) MB ANE)")
            return .loaded(readyRuntime)
        }
        lastLoadWorkTask = Task { _ = try? await work.value }

        loadTask = Task { [weak self] in
            do {
                let outcome = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard let self, self.loadGeneration == activeGen else { return }
                self.loadTask = nil

                switch outcome {
                case .notInstalled, .lowMemory:
                    return
                case .notOnNeuralEngine:
                    self.setAsideInProcess = true
                    Self.logger.notice("cohere-nano: model did not land on Neural Engine; falling back to Apple Speech")
                    return
                case .loaded(let readyRuntime):
                    guard !Task.isCancelled else { return }
                    if let warnedAt = self.lastMemoryWarningAt, warnedAt >= startedAt {
                        return
                    }
                    self.cachedRuntime = readyRuntime
                    let elapsed = Date().timeIntervalSince(startedAt)
                    let finalMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    Self.logger.notice(
                        "cohere-nano: ready in \(elapsed, format: .fixed(precision: 2), privacy: .public)s (footprint=\(finalMem.footprint >> 20, privacy: .public)MB avail=\(finalMem.available >> 20, privacy: .public)MB neural=\(finalMem.neural >> 20, privacy: .public)MB)"
                    )
                }
            } catch is CancellationError {
                guard let self, self.loadGeneration == activeGen else { return }
                self.loadTask = nil
            } catch {
                guard let self, self.loadGeneration == activeGen else { return }
                self.loadTask = nil
                self.setAsideInProcess = true
                Self.logger.error("cohere-nano: load failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Marks an in-flight Core ML load as a clean dismissal so a routine OS extension termination
    /// after the user dismisses the keyboard is never miscounted as a Jetsam OOM crash.
    func handleDisappear() {
        if loadTask != nil {
            let gen = loadGeneration
            let guardCopy = loadGuard
            dismissedLoadGeneration.withLock { dismissedGen in
                dismissedGen = max(dismissedGen, gen)
                guardCopy.markCleanDismissal()
            }
        }
    }

    func handleMemoryWarning() {
        lastMemoryWarningAt = Date()
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        cancelLiveTranscription()
        if isTranscribing {
            releaseAfterTranscription = true
        } else {
            releaseCachedRuntime()
        }
        Task {
            await AppleOnDeviceTranscriber.releaseRetainedModels()
        }
    }

    /// Starts live background transcription while the user is speaking:
    /// - When Cohere Nano is active and loaded, observes 16 kHz PCM for overlapped `>= 18 s` chunking
    ///   (keeping `< 18 s` clips 100% single-pass in memory).
    /// - When Apple Speech is active (or Cohere Nano is not yet loaded in memory), streams PCM directly
    ///   into `SpeechAnalyzer` in real time so post-Done wait only finalizes the trailing audio window.
    func beginLiveTranscription(config: DictationConfig) {
        cancelLiveTranscription()
        let languageCode = DictationLanguage.resolved(from: config.language).rawValue

        if config.transcriptionEngine == .cohereNano,
           cachedRuntime != nil,
           !isTranscribing,
           CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: 32) {
            let tokenID = CohereNanoModelStore.tokenID(for: languageCode)
            liveSessionGeneration &+= 1
            liveSession = LiveChunkSession(
                generation: liveSessionGeneration,
                config: config,
                languageTokenID: tokenID
            )
            return
        }

        let vocabTerms = config.effectiveVocabulary.keys.sorted()
        if let appleSession = AppleOnDeviceTranscriber.makeLiveSession(
            languageCode: languageCode,
            vocabularyTerms: vocabTerms
        ) {
            liveAppleSpeechSession = appleSession
            liveAppleSpeechLanguage = languageCode
        }
    }

    /// Feeds live PCM16 audio captured during recording into either Cohere Nano's live chunker
    /// or Apple Speech's real-time `SpeechAnalyzer` stream.
    func appendLivePCM16(_ pcm16Data: Data, sampleRate: Double) {
        if let appleSession = liveAppleSpeechSession {
            appleSession.append(pcm16Data: pcm16Data, sampleRate: sampleRate)
            return
        }
        guard var session = liveSession, !session.failed else { return }
        guard abs(sampleRate - CohereNanoFrontend.sampleRate) < 1.0 else {
            cancelLiveTranscription()
            return
        }
        guard let runtime = cachedRuntime else {
            cancelLiveTranscription()
            return
        }

        let readyChunks = session.chunker.append(pcm16Data: pcm16Data)
        guard !readyChunks.isEmpty else {
            liveSession = session
            return
        }

        let tokenID = session.languageTokenID
        let transcriptMode = CohereNanoTranscriptMode.recommended(for: session.config)
        for chunk in readyChunks {
            guard !CohereNanoFrontend.isSilent(chunk[...]) else { continue }
            guard CohereNanoModelStore.allowsKeyboardTranscription(
                audioSeconds: Double(chunk.count) / CohereNanoFrontend.sampleRate
            ) else {
                session.failed = true
                session.inFlightTask?.cancel()
                session.inFlightTask = nil
                liveSession = session
                return
            }
            session.emittedAnyChunk = true
            let previousTask = session.inFlightTask
            let priorRuntimeWork = lastRuntimeWorkTask
            let nextTask = Task.detached(priority: .userInitiated) { () async throws -> [String] in
                await priorRuntimeWork?.value
                var accumulated = try await (previousTask?.value ?? [])
                try Task.checkCancellation()
                let text = try runtime.transcribe(
                    samples: chunk,
                    languageTokenID: tokenID,
                    transcriptMode: transcriptMode
                )
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    accumulated.append(trimmed)
                }
                return accumulated
            }
            session.inFlightTask = nextTask
            lastRuntimeWorkTask = Task { _ = try? await nextTask.value }
        }
        liveSession = session
    }

    func cancelLiveTranscription() {
        liveSessionGeneration &+= 1
        liveSession?.inFlightTask?.cancel()
        liveSession?.chunker.reset()
        liveSession = nil
        liveAppleSpeechSession?.cancel()
        liveAppleSpeechSession = nil
        liveAppleSpeechLanguage = nil
    }

    func transcribe(wavURL: URL, config: DictationConfig) async throws -> String {
        try await transcribeWithEngine(wavURL: wavURL, config: config).text
    }

    func transcribeWithEngine(wavURL: URL, config: DictationConfig) async throws -> LocalTranscriptionOutput {
        noteLaunchOnce()
        let languageCode = DictationLanguage.resolved(from: config.language).rawValue
        let activeLiveSession = liveSession
        liveSession = nil
        let activeAppleSession = liveAppleSpeechSession
        let activeAppleLanguage = liveAppleSpeechLanguage
        liveAppleSpeechSession = nil
        liveAppleSpeechLanguage = nil

        if config.transcriptionEngine == .cohereNano,
           let runtime = cachedRuntime,
           !isTranscribing {
            // Fast path A: Live chunk session captured PCM in memory (and may already have
            // finished earlier chunks in the background on long >= 18s recordings!).
            let expectedTokenID = CohereNanoModelStore.tokenID(for: languageCode)
            if var session = activeLiveSession,
               !session.failed,
               session.languageTokenID == expectedTokenID {
                let tailSamples = session.chunker.flushTail()
                let tailSeconds = Double(tailSamples.count) / CohereNanoFrontend.sampleRate
                let tailAllowed = tailSamples.isEmpty || CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: tailSeconds)
                let canUseLivePath = tailAllowed && (session.emittedAnyChunk || !tailSamples.isEmpty)

                if canUseLivePath {
                    isTranscribing = true
                    defer {
                        isTranscribing = false
                        if releaseAfterTranscription {
                            releaseAfterTranscription = false
                            releaseCachedRuntime()
                        }
                    }
                    let tokenID = session.languageTokenID
                    let transcriptMode = CohereNanoTranscriptMode.recommended(for: config)
                    let priorTask = session.inFlightTask
                    let priorRuntimeWork = lastRuntimeWorkTask
                    let work = Task.detached(priority: .userInitiated) { () async throws -> String in
                        await priorRuntimeWork?.value
                        var parts = try await (priorTask?.value ?? [])
                        try Task.checkCancellation()
                        if !tailSamples.isEmpty,
                           !CohereNanoFrontend.isSilent(tailSamples[...]) {
                            let tailText = try runtime.transcribe(
                                samples: tailSamples,
                                languageTokenID: tokenID,
                                transcriptMode: transcriptMode
                            )
                            let trimmedTail = tailText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmedTail.isEmpty {
                                parts.append(trimmedTail)
                            }
                        }
                        return CohereNanoFrontend.joinTranscripts(parts)
                    }
                    lastRuntimeWorkTask = Task { _ = try? await work.value }
                    do {
                        let text = try await withTaskCancellationHandler {
                            try await work.value
                        } onCancel: {
                            priorTask?.cancel()
                            work.cancel()
                        }
                        activeAppleSession?.cancel()
                        return LocalTranscriptionOutput(
                            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                            engine: .cohereNano
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled {
                            throw CancellationError()
                        }
                        Self.logger.error("cohere-nano: live chunk transcribe failed, falling back: \(error.localizedDescription, privacy: .public)")
                        releaseCachedRuntime()
                    }
                } else {
                    session.inFlightTask?.cancel()
                }
            } else {
                activeLiveSession?.inFlightTask?.cancel()
            }

            // Fast path B: Disk WAV transcription (used on retryLastDictation or if live chunking didn't run).
            let estimatedSeconds = Self.estimatedPCM16DurationSeconds(at: wavURL)
            if let runtime = cachedRuntime,
               !isTranscribing,
               CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: estimatedSeconds) {
                isTranscribing = true
                defer {
                    isTranscribing = false
                    if releaseAfterTranscription {
                        releaseAfterTranscription = false
                        releaseCachedRuntime()
                    }
                }
                let tokenID = CohereNanoModelStore.tokenID(for: languageCode)
                let transcriptMode = CohereNanoTranscriptMode.recommended(for: config)
                let priorRuntimeWork = lastRuntimeWorkTask
                let work = Task.detached(priority: .userInitiated) {
                    await priorRuntimeWork?.value
                    try Task.checkCancellation()
                    return try runtime.transcribe(
                        audioURL: wavURL,
                        languageTokenID: tokenID,
                        transcriptMode: transcriptMode
                    )
                }
                lastRuntimeWorkTask = Task { _ = try? await work.value }
                do {
                    let text = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                    // Cohere Nano succeeded cleanly; do not double-run Apple Speech on silence/empty output.
                    activeAppleSession?.cancel()
                    return LocalTranscriptionOutput(
                        text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                        engine: .cohereNano
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    Self.logger.error("cohere-nano: transcribe failed, falling back to Apple Speech: \(error.localizedDescription, privacy: .public)")
                    releaseCachedRuntime()
                }
            }
        } else {
            activeLiveSession?.inFlightTask?.cancel()
        }

        try Task.checkCancellation()

        // Fast path C: Live-streaming Apple SpeechAnalyzer already processed audio during recording.
        if let appleSession = activeAppleSession {
            if activeAppleLanguage == languageCode {
                do {
                    let streamedText = try await appleSession.finish()
                    let trimmed = streamedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return LocalTranscriptionOutput(text: trimmed, engine: .appleSpeech)
                    }
                    Self.logger.notice("apple-speech: live stream returned empty text; retrying batch file transcription")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    Self.logger.error("apple-speech: live stream failed, falling back to batch WAV: \(error.localizedDescription, privacy: .public)")
                }
            } else {
                appleSession.cancel()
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

    // MARK: - Private

    private func noteLaunchOnce() {
        guard !notedLaunch else { return }
        notedLaunch = true
        loadGuard.noteLaunch()
    }

    private func cancelLoadAndRelease() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        setAsideInProcess = false
        if isTranscribing {
            releaseAfterTranscription = true
        } else {
            releaseCachedRuntime()
        }
    }

    private func releaseCachedRuntime() {
        cachedRuntime = nil
    }

    /// Estimates duration from the WAV header's actual byte rate (falling back to 16 kHz mono
    /// 32,000 bytes/sec) so lower-rate Bluetooth HFP (8 kHz) clips aren't underestimated.
    static func estimatedPCM16DurationSeconds(at url: URL) -> Double {
        guard let bytes = CohereNanoModelStore.fileSize(of: url), bytes > 44 else { return 0 }
        var bytesPerSecond = 32_000.0
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let header = try? handle.read(upToCount: 44), header.count >= 32 {
                let byteRate = header.withUnsafeBytes { raw -> UInt32 in
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
                }
                if byteRate >= 4_000 && byteRate <= 768_000 {
                    bytesPerSecond = Double(byteRate)
                }
            }
        }
        return Double(bytes - 44) / bytesPerSecond
    }

    nonisolated private static var hasNeuralEngine: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return MLModel.availableComputeDevices.contains { device in
            if case .neuralEngine = device { return true }
            return false
        }
        #endif
    }

    nonisolated private static func plansNeuralEngine(_ encoderURL: URL) async -> Bool {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        guard let plan = try? await MLComputePlan.load(contentsOf: encoderURL, configuration: config),
              case .program(let program) = plan.modelStructure else {
            return false
        }
        var neural = 0.0
        var total = 0.0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let weight = plan.estimatedCost(of: operation)?.weight ?? 0
                total += weight
                if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred {
                    neural += weight
                }
                operation.blocks.forEach(walk)
            }
        }
        program.functions.values.forEach { walk($0.block) }
        return total > 0 && neural / total >= 0.5
    }
}
