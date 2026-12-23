import AVFAudio
import ClearDictationKit
import Foundation
import Observation
import UIKit

/// Tracks and deduplicates companion-app `CohereNanoRuntime` warm-up so Dictionary pronunciation
/// capture is instant and transparently reports one-time Neural Engine compilation when cold.
@MainActor
@Observable
final class CompanionPronunciationWarmup {
    static let shared = CompanionPronunciationWarmup()

    private(set) var isWarmingUp = false
    private(set) var isColdCompiling = false
    private(set) var warmupStartedAt: Date?
    private(set) var isRuntimeLoaded = false

    @ObservationIgnored private var warmupTask: Task<Void, Never>?

    private static let markerFilename = "cleardictation.cohereNano.app-e5rt-warmed.txt"

    private static var markerURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(markerFilename, isDirectory: false)
    }

    private static let appBinaryUUID: String? = Bundle.main.executableURL.flatMap {
        CohereNanoModelStore.readMachOUUID(at: $0)
    }

    static func appWarmupToken(for sha256: String = CohereNanoModelStore.release.sha256) -> String {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        if let uuid = appBinaryUUID, !uuid.isEmpty {
            return "\(sha256)|\(osVersion)|\(build)|\(uuid)"
        }
        return "\(sha256)|\(osVersion)|\(build)"
    }

    static func isAppRuntimeWarmed() -> Bool {
        guard let raw = try? String(contentsOf: markerURL, encoding: .utf8) else {
            return false
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines) == appWarmupToken()
    }

    static func markAppRuntimeWarmed() {
        let token = appWarmupToken()
        let url = markerURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? Data(token.utf8).write(to: url, options: .atomic)
    }

    /// Quietly performs the companion app's one-time Cohere Nano E5RT compilation on launch
    /// (only when not already cached on disk and when the keyboard isn't awaiting its own ANE setup).
    func prewarmOnAppLaunchIfNeeded() {
        guard !Self.isAppRuntimeWarmed() else { return }
        guard !CohereNanoDownloadManager.shared.isBusy,
              !LocalCleanupDownloadManager.shared.isBusy else {
            return
        }
        // Check persisted App Group warmup markers directly rather than relying on async
        // download-manager `state` (which starts `.notInstalled` on cold launch before disk
        // inspection resolves) so we never contend with `aned` while the keyboard still needs setup.
        guard !CohereNanoModelStore.isKeyboardWarmupInProgress(),
              CohereNanoModelStore.isInstalled(),
              CohereNanoModelStore.isKeyboardWarmupRecorded() else {
            return
        }
        if LocalCleanupModelStore.isInstalled(),
           LocalCleanupModelStore.isKeyboardEligible(),
           !LocalCleanupModelStore.isKeyboardWarmupRecorded() {
            return
        }
        prewarm(priority: .utility)
    }

    /// Warms (or reloads from disk cache) Cohere Nano when opening Dictionary or the Term editor
    /// so tapping the pronunciation mic finishes in ~150 ms.
    func prewarmForDictionary() {
        guard !CohereNanoDownloadManager.shared.isBusy else { return }
        prewarm(priority: .userInitiated)
    }

    func reset() {
        warmupTask?.cancel()
        warmupTask = nil
        isWarmingUp = false
        isColdCompiling = false
        warmupStartedAt = nil
        isRuntimeLoaded = false
        try? FileManager.default.removeItem(at: Self.markerURL)
        Task.detached(priority: .utility) {
            await CompanionPronunciationTranscriber.shared.evict()
        }
    }

    func markLoadedState(_ loaded: Bool) {
        if isRuntimeLoaded != loaded {
            isRuntimeLoaded = loaded
        }
    }

    func updateLoadingState(isLoading: Bool, isCold: Bool) {
        if isLoading {
            isWarmingUp = true
            isColdCompiling = isCold
            if warmupStartedAt == nil {
                warmupStartedAt = Date()
            }
        } else {
            isWarmingUp = false
            isColdCompiling = false
            warmupStartedAt = nil
        }
    }

    private func prewarm(priority: TaskPriority) {
        guard warmupTask == nil, !isRuntimeLoaded else { return }
        guard CohereNanoModelStore.isInstalled() else { return }
        warmupTask = Task { @MainActor [weak self] in
            defer { self?.warmupTask = nil }
            do {
                try await Task.detached(priority: priority) {
                    try await CompanionPronunciationTranscriber.shared.prewarm()
                }.value
            } catch {
                // Best-effort prewarm; explicit mic tap will surface any real error.
            }
        }
    }
}

/// Lightweight companion-app actor caching `CohereNanoRuntime` for instant repeat pronunciation
/// captures while staying completely separate from the keyboard extension's process memory.
private actor CompanionPronunciationTranscriber {
    static let shared = CompanionPronunciationTranscriber()
    private static let idleTTL: Duration = .seconds(90)

    private var cachedCohere: CohereNanoRuntime?
    private var cachedInstalled: CohereNanoModelStore.Installed?
    private var inFlightLoad: Task<CohereNanoRuntime, Error>?
    private var evictionTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    func prewarm() async throws {
        _ = try await ensureLoaded()
        scheduleEviction()
    }

    func transcribe(
        wavURL: URL,
        engine: TranscriptionEngine,
        languageCode: String
    ) async throws -> String {
        switch engine {
        case .cohereNano:
            let runtime = try await ensureLoaded()
            let langToken = CohereNanoModelStore.tokenID(for: languageCode)
            let text = try runtime.transcribe(
                audioURL: wavURL,
                languageTokenID: langToken,
                transcriptMode: .verbatim
            )
            scheduleEviction()
            return text

        case .appleSpeech:
            return try await AppleOnDeviceTranscriber.transcribe(
                wavURL: wavURL,
                languageCode: languageCode,
                vocabularyTerms: []
            )
        }
    }

    func evict() {
        generation &+= 1
        evictionTask?.cancel()
        evictionTask = nil
        inFlightLoad?.cancel()
        inFlightLoad = nil
        cachedCohere = nil
        cachedInstalled = nil
        Task { @MainActor in
            CompanionPronunciationWarmup.shared.markLoadedState(false)
        }
    }

    private func ensureLoaded() async throws -> CohereNanoRuntime {
        evictionTask?.cancel()
        evictionTask = nil

        guard let installed = CohereNanoModelStore.installed() else {
            throw DictionaryPronunciationError.cohereNotInstalled
        }
        if let existing = cachedCohere, cachedInstalled == installed {
            return existing
        }
        if let existingTask = inFlightLoad {
            return try await existingTask.value
        }

        let isCold = await MainActor.run { !CompanionPronunciationWarmup.isAppRuntimeWarmed() }
        await MainActor.run {
            CompanionPronunciationWarmup.shared.updateLoadingState(isLoading: true, isCold: isCold)
        }

        let loadTask = Task.detached(priority: .userInitiated) {
            try CohereNanoRuntime(installed: installed)
        }
        inFlightLoad = loadTask

        do {
            let loaded = try await loadTask.value
            inFlightLoad = nil
            cachedCohere = loaded
            cachedInstalled = installed
            await MainActor.run {
                CompanionPronunciationWarmup.markAppRuntimeWarmed()
                CompanionPronunciationWarmup.shared.markLoadedState(true)
                CompanionPronunciationWarmup.shared.updateLoadingState(isLoading: false, isCold: false)
            }
            return loaded
        } catch {
            inFlightLoad = nil
            await MainActor.run {
                CompanionPronunciationWarmup.shared.updateLoadingState(isLoading: false, isCold: false)
            }
            throw error
        }
    }

    private func scheduleEviction() {
        generation &+= 1
        let expectedGen = generation
        evictionTask?.cancel()
        evictionTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleTTL)
            guard !Task.isCancelled, let self else { return }
            await self.evictIfIdle(expectedGeneration: expectedGen)
        }
    }

    private func evictIfIdle(expectedGeneration: UInt64) {
        guard generation == expectedGeneration else { return }
        cachedCohere = nil
        cachedInstalled = nil
        evictionTask = nil
        Task { @MainActor in
            CompanionPronunciationWarmup.shared.markLoadedState(false)
        }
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
            "Download Clear Speech in Settings to capture how speech hears this word."
        case .recorderFailed:
            "Couldn’t start the microphone. Try again."
        case .noSpeechDetected:
            "Didn’t catch a word — hold the mic and say it clearly."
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
    @ObservationIgnored private var standbyRecorder: AVAudioRecorder?
    @ObservationIgnored private var standbyFileURL: URL?
    @ObservationIgnored private var activeFileURL: URL?
    @ObservationIgnored private var recordingStartedAt: Date?
    @ObservationIgnored private var isAudioSessionPrimed = false
    @ObservationIgnored private var activeCapture: (targetTerm: String, engine: TranscriptionEngine, languageCode: String, onCapturedAlias: @MainActor (String) -> Void)?
    @ObservationIgnored private var autoStopTask: Task<Void, Never>?
    @ObservationIgnored private var transcribeTask: Task<Void, Never>?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var pendingReleaseBeforeStart = false
    @ObservationIgnored private var startHaptic = UIImpactFeedbackGenerator(style: .light)
    @ObservationIgnored private var stopHaptic = UIImpactFeedbackGenerator(style: .soft)

    private static let minimumHoldDuration: TimeInterval = 0.18

    nonisolated private static func makeRecorderSettings() -> [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }

    var isBusy: Bool {
        phase != .idle
    }

    /// Pre-warms haptics, `AVAudioSession` (when no other media is playing), and a standby
    /// `AVAudioRecorder` off the main thread so press-and-hold starts recording instantaneously.
    func prepareForInstantHold() {
        startHaptic.prepare()
        stopHaptic.prepare()
        guard AVAudioApplication.shared.recordPermission == .granted else { return }
        guard standbyRecorder == nil, prepareTask == nil else { return }
        let shouldActivateNow = !AVAudioSession.sharedInstance().isOtherAudioPlaying
        prepareTask = Task { @MainActor [weak self] in
            defer { self?.prepareTask = nil }
            let prepared = await Task.detached(priority: .userInitiated) { () -> (AVAudioRecorder, URL, Bool)? in
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(
                        .playAndRecord,
                        mode: .measurement,
                        options: [.defaultToSpeaker, .allowBluetoothHFP]
                    )
                    if shouldActivateNow {
                        try session.setActive(true)
                    }
                    let wavURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("dict-pronunciation-\(UUID().uuidString).wav")
                    let rec = try AVAudioRecorder(url: wavURL, settings: Self.makeRecorderSettings())
                    rec.prepareToRecord()
                    return (rec, wavURL, shouldActivateNow)
                } catch {
                    return nil
                }
            }.value
            guard let self, !Task.isCancelled, let (rec, url, activated) = prepared else {
                if let (_, url, activated) = prepared {
                    try? FileManager.default.removeItem(at: url)
                    if activated {
                        Task.detached(priority: .utility) {
                            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                        }
                    }
                }
                return
            }
            if self.phase == .idle && self.standbyRecorder == nil {
                self.standbyRecorder = rec
                self.standbyFileURL = url
                if activated {
                    self.isAudioSessionPrimed = true
                }
            } else {
                try? FileManager.default.removeItem(at: url)
                if activated && self.phase == .idle && !self.isAudioSessionPrimed {
                    Task.detached(priority: .utility) {
                        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                    }
                }
            }
        }
    }

    func beginHoldToRecord(
        targetTerm: String,
        engine: TranscriptionEngine,
        languageCode: String,
        onCapturedAlias: @escaping @MainActor (String) -> Void
    ) {
        guard phase == .idle else { return }
        startRecording(
            targetTerm: targetTerm,
            engine: engine,
            languageCode: languageCode,
            onCapturedAlias: onCapturedAlias
        )
    }

    func endHoldToRecord() {
        guard phase == .recording, let capture = activeCapture else { return }
        if startTask != nil && recorder == nil {
            pendingReleaseBeforeStart = true
            return
        }
        let elapsed = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        if elapsed < Self.minimumHoldDuration {
            cancelRecordingOnly()
            feedbackMessage = "Press and hold while saying the word, then let go."
            feedbackIsError = false
            return
        }
        stopHaptic.impactOccurred()
        stopHaptic.prepare()
        stopAndTranscribe(
            targetTerm: capture.targetTerm,
            engine: capture.engine,
            languageCode: capture.languageCode,
            onCapturedAlias: capture.onCapturedAlias
        )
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
        prepareTask?.cancel()
        prepareTask = nil
        cancelRecordingOnly()
        discardStandbyRecorder()
        transcribeTask?.cancel()
        transcribeTask = nil
        if isAudioSessionPrimed {
            isAudioSessionPrimed = false
            Task.detached(priority: .utility) {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        phase = .idle
    }

    private func discardStandbyRecorder() {
        standbyRecorder?.stop()
        standbyRecorder = nil
        if let url = standbyFileURL {
            try? FileManager.default.removeItem(at: url)
            standbyFileURL = nil
        }
    }

    private func cancelRecordingOnly() {
        startTask?.cancel()
        startTask = nil
        pendingReleaseBeforeStart = false
        autoStopTask?.cancel()
        autoStopTask = nil
        recordingStartedAt = nil
        activeCapture = nil
        recorder?.stop()
        recorder = nil
        if let url = activeFileURL {
            try? FileManager.default.removeItem(at: url)
            activeFileURL = nil
        }
        if phase == .recording {
            phase = .idle
        }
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

        switch AVAudioApplication.shared.recordPermission {
        case .denied:
            feedbackMessage = DictionaryPronunciationError.microphoneDenied.errorDescription
            feedbackIsError = true
            return
        case .undetermined:
            Task { @MainActor [weak self] in
                let granted = await AVAudioApplication.requestRecordPermission()
                guard let self else { return }
                if granted {
                    self.prepareForInstantHold()
                    self.feedbackMessage = "Microphone ready — press and hold to record."
                    self.feedbackIsError = false
                } else {
                    self.feedbackMessage = DictionaryPronunciationError.microphoneDenied.errorDescription
                    self.feedbackIsError = true
                }
            }
            return
        case .granted:
            break
        @unknown default:
            break
        }

        // Instantaneous visual & haptic response on touch-down (frame 0).
        self.activeCapture = (targetTerm, engine, languageCode, onCapturedAlias)
        self.recordingStartedAt = Date()
        self.pendingReleaseBeforeStart = false
        self.phase = .recording
        self.startHaptic.impactOccurred()
        self.startHaptic.prepare()

        // Fast path: audio session + standby recorder are already primed -> < 5 ms start!
        if isAudioSessionPrimed, let rec = standbyRecorder, let wavURL = standbyFileURL {
            standbyRecorder = nil
            standbyFileURL = nil
            if rec.record() {
                self.recorder = rec
                self.activeFileURL = wavURL
                scheduleAutoStop(
                    targetTerm: targetTerm,
                    engine: engine,
                    languageCode: languageCode,
                    onCapturedAlias: onCapturedAlias
                )
                return
            } else {
                try? FileManager.default.removeItem(at: wavURL)
            }
        }

        // Fallback path (e.g. other media was playing or first press before background prime finished):
        // activate AVAudioSession off the main thread so the UI stays responsive.
        let existingStandby = standbyRecorder
        let existingStandbyURL = standbyFileURL
        standbyRecorder = nil
        standbyFileURL = nil

        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            let started = await Task.detached(priority: .high) { () -> Result<(AVAudioRecorder, URL), Error> in
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(
                        .playAndRecord,
                        mode: .measurement,
                        options: [.defaultToSpeaker, .allowBluetoothHFP]
                    )
                    try session.setActive(true)

                    let rec: AVAudioRecorder
                    let wavURL: URL
                    if let existingStandby, let existingStandbyURL {
                        rec = existingStandby
                        wavURL = existingStandbyURL
                    } else {
                        wavURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent("dict-pronunciation-\(UUID().uuidString).wav")
                        rec = try AVAudioRecorder(url: wavURL, settings: Self.makeRecorderSettings())
                        rec.prepareToRecord()
                    }
                    guard rec.record() else {
                        try? FileManager.default.removeItem(at: wavURL)
                        return .failure(DictionaryPronunciationError.recorderFailed)
                    }
                    return .success((rec, wavURL))
                } catch {
                    if let existingStandbyURL {
                        try? FileManager.default.removeItem(at: existingStandbyURL)
                    }
                    return .failure(error)
                }
            }.value

            guard let self else {
                if case .success(let (rec, url)) = started {
                    rec.stop()
                    try? FileManager.default.removeItem(at: url)
                }
                return
            }
            self.startTask = nil
            guard !Task.isCancelled, self.phase == .recording else {
                if case .success(let (rec, url)) = started {
                    rec.stop()
                    try? FileManager.default.removeItem(at: url)
                }
                return
            }

            switch started {
            case .success(let (rec, wavURL)):
                self.isAudioSessionPrimed = true
                self.recorder = rec
                self.activeFileURL = wavURL
                if self.pendingReleaseBeforeStart {
                    self.pendingReleaseBeforeStart = false
                    self.cancelRecordingOnly()
                    self.feedbackMessage = "Press and hold while saying the word, then let go."
                    self.feedbackIsError = false
                    self.prepareForInstantHold()
                    return
                }
                self.scheduleAutoStop(
                    targetTerm: targetTerm,
                    engine: engine,
                    languageCode: languageCode,
                    onCapturedAlias: onCapturedAlias
                )
            case .failure(let error):
                self.cancelRecordingOnly()
                self.feedbackMessage = error.localizedDescription
                self.feedbackIsError = true
            }
        }
    }

    private func scheduleAutoStop(
        targetTerm: String,
        engine: TranscriptionEngine,
        languageCode: String,
        onCapturedAlias: @escaping @MainActor (String) -> Void
    ) {
        autoStopTask?.cancel()
        autoStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, self.phase == .recording else { return }
            self.stopAndTranscribe(
                targetTerm: targetTerm,
                engine: engine,
                languageCode: languageCode,
                onCapturedAlias: onCapturedAlias
            )
        }
    }

    private func stopAndTranscribe(
        targetTerm: String,
        engine: TranscriptionEngine,
        languageCode: String,
        onCapturedAlias: @escaping @MainActor (String) -> Void
    ) {
        startTask?.cancel()
        startTask = nil
        pendingReleaseBeforeStart = false
        autoStopTask?.cancel()
        autoStopTask = nil
        recordingStartedAt = nil
        activeCapture = nil
        recorder?.stop()
        recorder = nil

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
                self.prepareForInstantHold()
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
                self.prepareForInstantHold()
                self.feedbackMessage = error.localizedDescription
                self.feedbackIsError = true
            }
        }
    }
}
