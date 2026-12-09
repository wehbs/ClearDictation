import ClearDictationKit
import Foundation

/// Non-blocking on-device transcription coordinator inside `ClearDictationKeyboard`.
///
/// Key invariant: cold Core ML / Neural Engine loading NEVER blocks `transcribe(...)`.
/// `warmUpIfNeeded` runs `CohereNanoRuntime(installed:)` in a detached background task; if a
/// dictation finishes before Nano finishes loading (or if Nano is unavailable / short on memory),
/// `transcribe(...)` immediately falls back to iOS 26 `AppleOnDeviceTranscriber` with zero wait.
@MainActor
final class KeyboardLocalSTTRunner {
    static let shared = KeyboardLocalSTTRunner()

    private static let reloadCooldownAfterMemoryWarning: TimeInterval = 300

    private let loadGuard = CohereNanoLoadGuard()
    private var notedLaunch = false
    private var loadGeneration: UInt64 = 0
    private var cachedRuntime: CohereNanoRuntime?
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
        guard cachedRuntime == nil, loadTask == nil else { return }

        guard CohereNanoModelStore.isKeyboardEligible(),
              !loadGuard.lastLoadWasInterrupted else {
            return
        }

        if let warnedAt = lastMemoryWarningAt,
           Date().timeIntervalSince(warnedAt) < Self.reloadCooldownAfterMemoryWarning {
            return
        }

        guard CohereNanoModelStore.hasKeyboardMemoryHeadroom() else {
            return
        }

        loadGeneration &+= 1
        let activeGen = loadGeneration
        let startedAt = Date()
        let guardCopy = loadGuard
        loadTask = Task { [weak self] in
            // Perform filesystem check + Core ML load off @MainActor with explicit cancellation propagation.
            let work = Task.detached(priority: .utility) { () throws -> CohereNanoRuntime? in
                try Task.checkCancellation()
                guard let installed = CohereNanoModelStore.installed() else { return nil }
                guardCopy.beginLoad()
                do {
                    return try CohereNanoRuntime(installed: installed)
                } catch {
                    guardCopy.finishLoad(succeeded: false)
                    throw error
                }
            }
            do {
                let runtime = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard let self, self.loadGeneration == activeGen else { return }
                self.loadTask = nil
                guard let runtime else { return }
                guard !Task.isCancelled else {
                    guardCopy.finishLoad(succeeded: false)
                    return
                }
                if let warnedAt = self.lastMemoryWarningAt, warnedAt >= startedAt {
                    guardCopy.finishLoad(succeeded: false)
                    return
                }
                guardCopy.finishLoad(succeeded: true)
                self.cachedRuntime = runtime
            } catch {
                guard let self, self.loadGeneration == activeGen else { return }
                self.loadTask = nil
            }
        }
    }

    func cancelWarmUp() {
        guard loadTask != nil else { return }
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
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
        noteLaunchOnce()
        let languageCode = DictationLanguage.resolved(from: config.language).rawValue

        if config.transcriptionEngine == .cohereNano {
            if let runtime = cachedRuntime,
               !isTranscribing,
               CohereNanoModelStore.hasKeyboardMemoryHeadroom() {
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
                    return text.trimmingCharacters(in: .whitespacesAndNewlines)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    releaseCachedRuntime()
                }
            } else {
                // Kick off background warm-up if not already loading, and fall back immediately
                // to Apple Speech for this clip so the user never waits on cold ANE compilation.
                warmUpIfNeeded(for: .cohereNano)
            }
        }

        try Task.checkCancellation()
        let vocabTerms = config.effectiveVocabulary.keys.sorted()
        return try await AppleOnDeviceTranscriber.transcribe(
            wavURL: wavURL,
            languageCode: languageCode,
            vocabularyTerms: vocabTerms
        )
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
        if isTranscribing {
            releaseAfterTranscription = true
        } else {
            releaseCachedRuntime()
        }
    }

    private func releaseCachedRuntime() {
        cachedRuntime = nil
    }
}
