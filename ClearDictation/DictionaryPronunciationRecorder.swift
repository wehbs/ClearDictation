import AVFAudio
import ClearDictationKit
import Foundation
import Observation

/// Lightweight companion-app actor caching `CohereNanoRuntime` for instant repeat pronunciation
/// captures while staying completely separate from the keyboard extension's process memory.
private actor CompanionPronunciationTranscriber {
    static let shared = CompanionPronunciationTranscriber()

    private var cachedCohere: CohereNanoRuntime?
    private var cachedInstalled: CohereNanoModelStore.Installed?

    func transcribe(
        wavURL: URL,
        engine: TranscriptionEngine,
        languageCode: String
    ) async throws -> String {
        switch engine {
        case .cohereNano:
            guard let installed = CohereNanoModelStore.installed() else {
                throw DictionaryPronunciationError.cohereNotInstalled
            }
            let runtime: CohereNanoRuntime
            if let existing = cachedCohere, cachedInstalled == installed {
                runtime = existing
            } else {
                let loaded = try CohereNanoRuntime(installed: installed)
                cachedCohere = loaded
                cachedInstalled = installed
                runtime = loaded
            }
            let langToken = CohereNanoModelStore.tokenID(for: languageCode)
            return try runtime.transcribe(
                audioURL: wavURL,
                languageTokenID: langToken,
                transcriptMode: .verbatim
            )

        case .appleSpeech:
            return try await AppleOnDeviceTranscriber.transcribe(
                wavURL: wavURL,
                languageCode: languageCode,
                vocabularyTerms: []
            )
        }
    }

    func evict() {
        cachedCohere = nil
        cachedInstalled = nil
    }
}

enum DictionaryPronunciationError: LocalizedError {
    case microphoneDenied
    case cohereNotInstalled
    case recorderFailed
    case noSpeechDetected

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            "Allow microphone access in iOS Settings to record pronunciation."
        case .cohereNotInstalled:
            "Download Cohere Nano in Settings to capture how speech hears this word."
        case .recorderFailed:
            "Couldn’t start the microphone. Try again."
        case .noSpeechDetected:
            "Didn’t catch a word — tap the mic and say it clearly."
        }
    }
}

/// Companion-app voice recorder for the Dictionary editor: records a short 16 kHz mono WAV clip
/// (auto-capped at 5 seconds), runs the active on-device speech engine in `.verbatim` mode so
/// Clear Dictation learns the exact spelling ASR hears from the user's voice, and deletes the WAV.
@MainActor
@Observable
final class DictionaryPronunciationRecorder {
    enum Phase: Equatable {
        case idle
        case recording
        case transcribing
    }

    private(set) var phase: Phase = .idle
    private(set) var feedbackMessage: String?
    private(set) var feedbackIsError = false

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var activeFileURL: URL?
    @ObservationIgnored private var autoStopTask: Task<Void, Never>?
    @ObservationIgnored private var transcribeTask: Task<Void, Never>?

    var isBusy: Bool {
        phase != .idle
    }

    func toggleRecording(
        targetTerm: String,
        engine: TranscriptionEngine,
        languageCode: String,
        onCapturedAlias: @escaping @MainActor (String) -> Void
    ) {
        switch phase {
        case .idle:
            startRecording(
                targetTerm: targetTerm,
                engine: engine,
                languageCode: languageCode,
                onCapturedAlias: onCapturedAlias
            )
        case .recording:
            stopAndTranscribe(
                targetTerm: targetTerm,
                engine: engine,
                languageCode: languageCode,
                onCapturedAlias: onCapturedAlias
            )
        case .transcribing:
            break
        }
    }

    func cancel() {
        autoStopTask?.cancel()
        autoStopTask = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        recorder?.stop()
        recorder = nil
        if let url = activeFileURL {
            try? FileManager.default.removeItem(at: url)
            activeFileURL = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        phase = .idle
    }

    private func startRecording(
        targetTerm: String,
        engine: TranscriptionEngine,
        languageCode: String,
        onCapturedAlias: @escaping @MainActor (String) -> Void
    ) {
        feedbackMessage = nil
        feedbackIsError = false

        if engine == .cohereNano && !CohereNanoModelStore.isInstalled() {
            feedbackMessage = DictionaryPronunciationError.cohereNotInstalled.errorDescription
            feedbackIsError = true
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await AVAudioApplication.requestRecordPermission()
            guard granted else {
                self.feedbackMessage = DictionaryPronunciationError.microphoneDenied.errorDescription
                self.feedbackIsError = true
                return
            }

            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(
                    .playAndRecord,
                    mode: .measurement,
                    options: [.defaultToSpeaker, .allowBluetoothHFP]
                )
                try session.setActive(true)

                let wavURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("dict-pronunciation-\(UUID().uuidString).wav")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: 16_000.0,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                ]
                let rec = try AVAudioRecorder(url: wavURL, settings: settings)
                rec.prepareToRecord()
                guard rec.record() else {
                    try? FileManager.default.removeItem(at: wavURL)
                    throw DictionaryPronunciationError.recorderFailed
                }
                self.recorder = rec
                self.activeFileURL = wavURL
                self.phase = .recording

                // Auto-stop after 5 seconds so users never forget it's recording a single word.
                self.autoStopTask?.cancel()
                self.autoStopTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    guard let self, !Task.isCancelled, self.phase == .recording else { return }
                    self.stopAndTranscribe(
                        targetTerm: targetTerm,
                        engine: engine,
                        languageCode: languageCode,
                        onCapturedAlias: onCapturedAlias
                    )
                }
            } catch {
                self.feedbackMessage = error.localizedDescription
                self.feedbackIsError = true
                self.phase = .idle
            }
        }
    }

    private func stopAndTranscribe(
        targetTerm: String,
        engine: TranscriptionEngine,
        languageCode: String,
        onCapturedAlias: @escaping @MainActor (String) -> Void
    ) {
        autoStopTask?.cancel()
        autoStopTask = nil
        recorder?.stop()
        recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        guard let wavURL = activeFileURL else {
            phase = .idle
            return
        }
        activeFileURL = nil
        phase = .transcribing

        transcribeTask?.cancel()
        transcribeTask = Task { @MainActor [weak self] in
            defer { try? FileManager.default.removeItem(at: wavURL) }
            guard let self else { return }
            do {
                let raw = try await Task.detached(priority: .userInitiated) {
                    try await CompanionPronunciationTranscriber.shared.transcribe(
                        wavURL: wavURL,
                        engine: engine,
                        languageCode: languageCode
                    )
                }.value
                guard !Task.isCancelled else { return }
                let outcome = LocalCleanupSpanRetriever.normalizePronunciationCapture(
                    rawTranscript: raw,
                    targetTerm: targetTerm
                )
                self.phase = .idle
                switch outcome {
                case .empty:
                    self.feedbackMessage = DictionaryPronunciationError.noSpeechDetected.errorDescription
                    self.feedbackIsError = true
                case .alreadyExact(let heard):
                    self.feedbackMessage = "Speech already hears “\(heard)” cleanly — no alias needed."
                    self.feedbackIsError = false
                case .captured(let alias):
                    onCapturedAlias(alias)
                    self.feedbackMessage = "Speech heard “\(alias)” and saved it as a pronunciation clue."
                    self.feedbackIsError = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.phase = .idle
                self.feedbackMessage = error.localizedDescription
                self.feedbackIsError = true
            }
        }
    }
}
