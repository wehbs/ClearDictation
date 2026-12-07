import ClearDictationKit
import Foundation

/// Serializes on-device transcription inside `ClearDictationKeyboard` (Cohere Transcribe 2.0 Nano
/// on Apple Neural Engine, or iOS 26 Apple Speech `SpeechAnalyzer`), with strict memory guards and
/// automatic fallback to Apple Speech when Nano is unavailable or memory is tight.
actor KeyboardLocalSTTRunner {
    static let shared = KeyboardLocalSTTRunner()

    private static let reloadCooldownAfterMemoryWarning: TimeInterval = 300

    private let loadGuard = CohereNanoLoadGuard()
    private var notedLaunch = false
    private var cachedDirectory: URL?
    private var cachedRuntime: CohereNanoRuntime?
    private var isTranscribing = false
    private var releaseAfterTranscription = false
    private var lastMemoryWarningAt: Date?

    func warmUpIfNeeded(for engine: TranscriptionEngine) {
        noteLaunchOnce()
        guard engine == .cohereNano else {
            releaseCachedRuntime()
            return
        }
        guard cachedRuntime == nil else { return }
        _ = try? loadNanoRuntimeIfPermitted()
    }

    func handleMemoryWarning() {
        lastMemoryWarningAt = Date()
        if isTranscribing {
            releaseAfterTranscription = true
        } else {
            releaseCachedRuntime()
        }
    }

    func transcribe(wavURL: URL, config: DictationConfig) async throws -> String {
        noteLaunchOnce()

        if config.transcriptionEngine == .cohereNano,
           let runtime = try? loadNanoRuntimeIfPermitted() {
            isTranscribing = true
            defer {
                isTranscribing = false
                if releaseAfterTranscription {
                    releaseAfterTranscription = false
                    releaseCachedRuntime()
                }
            }
            let tokenID = CohereNanoModelStore.tokenID(for: config.language)
            do {
                let text = try runtime.transcribe(audioURL: wavURL, languageTokenID: tokenID)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            } catch {
                // Fall back to Apple Speech below if Core ML inference fails transiently.
                releaseCachedRuntime()
            }
        }

        let vocabTerms = config.vocabulary.keys.sorted()
        return try await AppleOnDeviceTranscriber.transcribe(
            wavURL: wavURL,
            languageCode: config.language,
            vocabularyTerms: vocabTerms
        )
    }

    // MARK: - Private

    private func noteLaunchOnce() {
        guard !notedLaunch else { return }
        notedLaunch = true
        loadGuard.noteLaunch()
    }

    private func releaseCachedRuntime() {
        cachedRuntime = nil
        cachedDirectory = nil
    }

    private func loadNanoRuntimeIfPermitted() throws -> CohereNanoRuntime? {
        guard CohereNanoModelStore.isKeyboardEligible(),
              !loadGuard.lastLoadWasInterrupted,
              let installed = CohereNanoModelStore.installed() else {
            return nil
        }

        if let existing = cachedRuntime, cachedDirectory == installed.directory {
            return existing
        }

        if let warnedAt = lastMemoryWarningAt,
           Date().timeIntervalSince(warnedAt) < Self.reloadCooldownAfterMemoryWarning {
            return nil
        }

        guard CohereNanoModelStore.hasKeyboardMemoryHeadroom() else {
            return nil
        }

        loadGuard.beginLoad()
        do {
            let runtime = try CohereNanoRuntime(installed: installed)
            loadGuard.finishLoad(succeeded: true)
            cachedRuntime = runtime
            cachedDirectory = installed.directory
            return runtime
        } catch {
            loadGuard.finishLoad(succeeded: false)
            releaseCachedRuntime()
            throw error
        }
    }
}
