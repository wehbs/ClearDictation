import ClearDictationKit
import CoreML
import Foundation
import os

/// Non-blocking on-device transcription coordinator inside `ClearDictationKeyboard`.
///
/// Key invariants (mirroring Hex's `KeyboardCohereNano`):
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

    private let loadGuard = CohereNanoLoadGuard()
    private var notedLaunch = false
    private var loadGeneration: UInt64 = 0
    private var cachedRuntime: CohereNanoRuntime?
    private var setAsideInProcess = false
    private var loadTask: Task<Void, Never>?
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

        enum LoadOutcome: Sendable {
            case notInstalled
            case lowMemory
            case notOnNeuralEngine
            case loaded(CohereNanoRuntime)
        }

        loadTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) { () async throws -> LoadOutcome in
                try Task.checkCancellation()
                guard let installed = CohereNanoModelStore.installed() else { return .notInstalled }

                let preMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                guard CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: preMem) else {
                    guardCopy.recordDiagnostic("Low headroom (\(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)")
                    return .lowMemory
                }

                guardCopy.recordDiagnostic("Loading (\(preMem.footprint >> 20) MB used, \(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)")
                guardCopy.beginLoad()
                var finishedOK = false
                defer { guardCopy.finishLoad(succeeded: finishedOK) }

                let neuralBefore = preMem.neural
                var runtime: CohereNanoRuntime? = try CohereNanoRuntime(installed: installed)
                let after = CohereNanoModelStore.KeyboardMemorySnapshot.current()

                let onEngine: Bool
                if after.neural >= neuralBefore,
                   after.neural - neuralBefore >= CohereNanoModelStore.minimumNeuralEngineLedgerDelta {
                    CohereNanoModelStore.markANEPlanVerified()
                    onEngine = true
                } else if after.neural == 0 {
                    if CohereNanoModelStore.isANEPlanVerified() {
                        // Already verified on Neural Engine in the companion app; avoid unloading and double-loading in keyboard.
                        onEngine = !Task.isCancelled
                    } else {
                        // Release before inspecting MLComputePlan so encoder weights are never resident twice.
                        runtime = nil
                        if await Self.plansNeuralEngine(installed.encoder), !Task.isCancelled {
                            CohereNanoModelStore.markANEPlanVerified()
                            runtime = try CohereNanoRuntime(installed: installed)
                            onEngine = !Task.isCancelled
                        } else {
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
            loadGuard.markCleanDismissal()
        }
    }

    func handleMemoryWarning() {
        lastMemoryWarningAt = Date()
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        if isTranscribing {
            releaseAfterTranscription = true
        } else {
            releaseCachedRuntime()
        }
        Task {
            await AppleOnDeviceTranscriber.releaseRetainedModels()
        }
    }

    func transcribe(wavURL: URL, config: DictationConfig) async throws -> String {
        try await transcribeWithEngine(wavURL: wavURL, config: config).text
    }

    func transcribeWithEngine(wavURL: URL, config: DictationConfig) async throws -> LocalTranscriptionOutput {
        noteLaunchOnce()
        let languageCode = DictationLanguage.resolved(from: config.language).rawValue

        if config.transcriptionEngine == .cohereNano {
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
                let work = Task.detached(priority: .userInitiated) {
                    try runtime.transcribe(audioURL: wavURL, languageTokenID: tokenID)
                }
                do {
                    let text = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                    // Cohere Nano succeeded cleanly; do not double-run Apple Speech on silence/empty output.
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

    /// Estimates duration of our 16 kHz mono 16-bit PCM WAV (32,000 bytes/sec after 44-byte header)
    /// with zero heap allocations.
    private static func estimatedPCM16DurationSeconds(at url: URL) -> Double {
        guard let bytes = CohereNanoModelStore.fileSize(of: url), bytes > 44 else { return 0 }
        return Double(bytes - 44) / 32_000.0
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
