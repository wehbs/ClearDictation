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
    private var cachedDirectory: URL?
    private var cachedRuntime: CohereNanoRuntime?
    private var loadTask: Task<Void, Never>?
    private var isTranscribing = false
    private var releaseAfterTranscription = false
    private var lastMemoryWarningAt: Date?

    var isNanoLoaded: Bool {
        cachedRuntime != nil
    }

    var isNanoLoading: Bool {
        loadTask != nil
    }

    func warmUpIfNeeded(for engine: TranscriptionEngine) {
        noteLaunchOnce()
        guard engine == .cohereNano else {
            cancelLoadAndRelease()
            return
        }
        guard cachedRuntime == nil, loadTask == nil else { return }

        guard CohereNanoModelStore.isKeyboardEligible(),
              !loadGuard.lastLoadWasInterrupted,
              let installed = CohereNanoModelStore.installed() else {
            return
        }

        if let warnedAt = lastMemoryWarningAt,
           Date().timeIntervalSince(warnedAt) < Self.reloadCooldownAfterMemoryWarning {
            return
        }

        guard CohereNanoModelStore.hasKeyboardMemoryHeadroom() else {
            return
        }

        let startedAt = Date()
        let guardCopy = loadGuard
        loadTask = Task { [weak self] in
            guardCopy.beginLoad()
            do {
                let runtime = try await Task.detached(priority: .utility) {
                    try CohereNanoRuntime(installed: installed)
                }.value
                guard let self, !Task.isCancelled else {
                    guardCopy.finishLoad(succeeded: false)
                    return
                }
                if let warnedAt = self.lastMemoryWarningAt, warnedAt >= startedAt {
                    guardCopy.finishLoad(succeeded: false)
                    self.loadTask = nil
                    return
                }
                guardCopy.finishLoad(succeeded: true)
                self.cachedRuntime = runtime
                self.cachedDirectory = installed.directory
                self.loadTask = nil
            } catch {
                guardCopy.finishLoad(succeeded: false)
                self?.loadTask = nil
            }
        }
    }

    func handleMemoryWarning() {
        lastMemoryWarningAt = Date()
        loadTask?.cancel()
        loadTask = nil
        if isTranscribing {
            releaseAfterTranscription = true
        } else {
            releaseCachedRuntime()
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
                do {
                    let text = try await Task.detached(priority: .userInitiated) {
                        try runtime.transcribe(audioURL: wavURL, languageTokenID: tokenID)
                    }.value
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return trimmed
                    }
                } catch {
                    releaseCachedRuntime()
                }
            } else {
                // Kick off background warm-up if not already loading, and fall back immediately
                // to Apple Speech for this clip so the user never waits on cold ANE compilation.
                warmUpIfNeeded(for: .cohereNano)
            }
        }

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
        cachedDirectory = nil
    }
}
