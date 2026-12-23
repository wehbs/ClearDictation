import AVFAudio
import ClearDictationKit
import Foundation
import Observation
import os
import UIKit

/// Tracks and deduplicates companion-app `CohereNanoRuntime` warm-up so Dictionary pronunciation
/// capture is instant, avoids contending with keyboard `ANECompilerService` compilation (including
/// Clear Cleanup's deferred background `prefill`), finishes cleanly across brief app switches, and
/// tracks active foreground elapsed time without counting background suspension.
@MainActor
@Observable
final class CompanionPronunciationWarmup {
    struct Dependencies {
        var isAppRuntimeWarmed: @Sendable () -> Bool
        var isCohereInstalled: @Sendable () -> Bool
        var isCohereDownloadBusy: @MainActor () -> Bool
        var isLocalCleanupDownloadBusy: @MainActor () -> Bool
        var isKeyboardWarmupInProgress: @Sendable () -> Bool
        var isKeyboardPrefillWarmupInProgress: @Sendable () -> Bool
        var isKeyboardSpeechWarmupRecorded: @Sendable () -> Bool
        var needsKeyboardLocalCleanupWarmup: @Sendable () -> Bool
        var prewarmAction: @Sendable (TaskPriority) async throws -> Void
        var evictAction: @Sendable () async -> Void
        var clearCompanionWarmupInProgress: @Sendable () -> Void
        var clearWarmedMarker: @Sendable () -> Void
        var beginBackgroundTask: @MainActor (String, @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
        var endBackgroundTask: @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void
        var now: @Sendable () -> Date
        var deferPollInterval: Duration
        var maxDeferPolls: Int

        static let live = Dependencies(
            isAppRuntimeWarmed: { CompanionPronunciationWarmup.isAppRuntimeWarmed() },
            isCohereInstalled: { CohereNanoModelStore.isInstalled() },
            isCohereDownloadBusy: { CohereNanoDownloadManager.shared.isBusy },
            isLocalCleanupDownloadBusy: { LocalCleanupDownloadManager.shared.isBusy },
            isKeyboardWarmupInProgress: { CohereNanoModelStore.isKeyboardWarmupInProgress() },
            isKeyboardPrefillWarmupInProgress: { LocalCleanupModelStore.isKeyboardPrefillWarmupInProgress() },
            isKeyboardSpeechWarmupRecorded: { CohereNanoModelStore.isKeyboardWarmupRecorded() },
            needsKeyboardLocalCleanupWarmup: {
                LocalCleanupModelStore.isInstalled()
                    && LocalCleanupModelStore.isKeyboardEligible()
                    && !LocalCleanupModelStore.isKeyboardWarmupRecorded()
            },
            prewarmAction: { priority in
                try await Task.detached(priority: priority) {
                    try await CompanionPronunciationTranscriber.shared.prewarm()
                }.value
            },
            evictAction: {
                await CompanionPronunciationTranscriber.shared.evict()
            },
            clearCompanionWarmupInProgress: {
                CohereNanoModelStore.setCompanionWarmupInProgress(false)
            },
            clearWarmedMarker: {
                try? FileManager.default.removeItem(at: CompanionPronunciationWarmup.markerURL)
            },
            beginBackgroundTask: { name, handler in
                UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: handler)
            },
            endBackgroundTask: { id in
                UIApplication.shared.endBackgroundTask(id)
            },
            now: { Date() },
            deferPollInterval: .milliseconds(1500),
            maxDeferPolls: 60
        )
    }

    private enum PrewarmTrigger: Equatable {
        case appLaunch
        case dictionary
    }

    static let shared = CompanionPronunciationWarmup()

    private(set) var isWarmingUp = false
    private(set) var isColdCompiling = false
    private(set) var warmupStartedAt: Date?
    private(set) var isRuntimeLoaded = false
    private(set) var accumulatedActiveWarmupSeconds: TimeInterval = 0
    private(set) var activeWarmupSegmentStartedAt: Date?
    private(set) var isAppActive = true

    @ObservationIgnored private let deps: Dependencies
    @ObservationIgnored private var warmupTask: Task<Void, Never>?
    @ObservationIgnored private var warmupGeneration: UInt64 = 0
    @ObservationIgnored private var deferredPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var deferredGeneration: UInt64 = 0
    @ObservationIgnored private var pendingDeferredTrigger: PrewarmTrigger?
    @ObservationIgnored private var pendingDeferredPriority: TaskPriority = .utility
    @ObservationIgnored private let backgroundTaskLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)

    nonisolated private static let markerFilename = "cleardictation.cohereNano.app-e5rt-warmed.txt"

    nonisolated private static var markerURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(markerFilename, isDirectory: false)
    }

    nonisolated private static let appBinaryUUID: String? = Bundle.main.executableURL.flatMap {
        CohereNanoModelStore.readMachOUUID(at: $0)
    }

    init(dependencies: Dependencies = .live) {
        self.deps = dependencies
    }

    nonisolated static func appWarmupToken(for sha256: String = CohereNanoModelStore.release.sha256) -> String {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        if let uuid = appBinaryUUID, !uuid.isEmpty {
            return "\(sha256)|\(osVersion)|\(build)|\(uuid)"
        }
        return "\(sha256)|\(osVersion)|\(build)"
    }

    nonisolated static func isAppRuntimeWarmed() -> Bool {
        guard let raw = try? String(contentsOf: markerURL, encoding: .utf8) else {
            return false
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines) == appWarmupToken()
    }

    nonisolated static func markAppRuntimeWarmed() {
        let token = appWarmupToken()
        let url = markerURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? Data(token.utf8).write(to: url, options: .atomic)
    }

    /// Quietly performs the companion app's one-time Cohere Nano E5RT compilation on launch or
    /// keyboard hide once the keyboard's own setup has finished. If `ANECompilerService` or a model
    /// download is actively busy (for example Clear Cleanup's deferred background `prefill`), waits
    /// cleanly instead of piling onto `ANECompilerService` concurrently.
    func prewarmOnAppLaunchIfNeeded() {
        guard !deps.isAppRuntimeWarmed(),
              !isRuntimeLoaded,
              warmupTask == nil,
              deps.isCohereInstalled() else {
            return
        }
        // Check persisted App Group warmup markers directly rather than relying on async
        // download-manager `state` (which starts `.notInstalled` on cold launch before disk
        // inspection resolves) so we never contend with `aned` while the keyboard still needs setup.
        guard deps.isKeyboardSpeechWarmupRecorded(),
              !deps.needsKeyboardLocalCleanupWarmup() else {
            return
        }
        if isANEContendedForColdPrewarm() {
            scheduleDeferredPrewarm(trigger: .appLaunch, priority: .utility)
            return
        }
        cancelDeferredPrewarm()
        prewarm(priority: .utility)
    }

    /// Warms (or reloads from disk cache) Cohere Nano when opening Dictionary or the Term editor
    /// so tapping the pronunciation mic finishes in ~150 ms. Warm reloads run immediately; cold
    /// compiles wait cleanly if Clear Cleanup downloads or keyboard ANE/`prefill` compilation are
    /// actively in flight.
    func prewarmForDictionary() {
        guard !deps.isCohereDownloadBusy(),
              !isRuntimeLoaded,
              warmupTask == nil,
              deps.isCohereInstalled() else {
            return
        }
        if deps.isAppRuntimeWarmed() {
            cancelDeferredPrewarm()
            prewarm(priority: .userInitiated)
            return
        }
        if isANEContendedForColdPrewarm() {
            scheduleDeferredPrewarm(trigger: .dictionary, priority: .userInitiated)
            return
        }
        cancelDeferredPrewarm()
        prewarm(priority: .userInitiated)
    }

    func handleAppBecameActive() {
        isAppActive = true
        if isWarmingUp && activeWarmupSegmentStartedAt == nil {
            activeWarmupSegmentStartedAt = deps.now()
        }
    }

    func handleAppBackgrounded() {
        isAppActive = false
        cancelDeferredPrewarm()
        if isWarmingUp, let segmentStart = activeWarmupSegmentStartedAt {
            accumulatedActiveWarmupSeconds += max(0, deps.now().timeIntervalSince(segmentStart))
            activeWarmupSegmentStartedAt = nil
        }
    }

    func elapsedActiveSeconds(at date: Date = Date()) -> Int {
        var total = accumulatedActiveWarmupSeconds
        if let segmentStart = activeWarmupSegmentStartedAt {
            total += max(0, date.timeIntervalSince(segmentStart))
        }
        return max(0, Int(total))
    }

    func reset() {
        cancelDeferredPrewarm()
        warmupGeneration &+= 1
        warmupTask?.cancel()
        warmupTask = nil
        isWarmingUp = false
        isColdCompiling = false
        warmupStartedAt = nil
        accumulatedActiveWarmupSeconds = 0
        activeWarmupSegmentStartedAt = nil
        isRuntimeLoaded = false
        endBackgroundWork()
        deps.clearCompanionWarmupInProgress()
        deps.clearWarmedMarker()
        let evict = deps.evictAction
        Task.detached(priority: .utility) {
            await evict()
        }
    }

    func markLoadedState(_ loaded: Bool) {
        if isRuntimeLoaded != loaded {
            isRuntimeLoaded = loaded
        }
    }

    func updateLoadingState(isLoading: Bool, isCold: Bool) {
        if isLoading {
            cancelDeferredPrewarm()
            let now = deps.now()
            if !isWarmingUp {
                accumulatedActiveWarmupSeconds = 0
                warmupStartedAt = now
                activeWarmupSegmentStartedAt = isAppActive ? now : nil
            }
            isWarmingUp = true
            isColdCompiling = isCold
            if isCold {
                beginBackgroundWorkIfNeeded()
            }
        } else {
            isWarmingUp = false
            isColdCompiling = false
            warmupStartedAt = nil
            accumulatedActiveWarmupSeconds = 0
            activeWarmupSegmentStartedAt = nil
            endBackgroundWork()
        }
    }

    var isDeferringPrewarmForTesting: Bool {
        deferredPrewarmTask != nil
    }

    private func isANEContendedForColdPrewarm() -> Bool {
        deps.isCohereDownloadBusy()
            || deps.isLocalCleanupDownloadBusy()
            || deps.isKeyboardWarmupInProgress()
            || deps.isKeyboardPrefillWarmupInProgress()
    }

    private func cancelDeferredPrewarm() {
        deferredGeneration &+= 1
        deferredPrewarmTask?.cancel()
        deferredPrewarmTask = nil
        pendingDeferredTrigger = nil
    }

    private func scheduleDeferredPrewarm(trigger: PrewarmTrigger, priority: TaskPriority) {
        if trigger == .dictionary {
            pendingDeferredTrigger = .dictionary
            pendingDeferredPriority = .userInitiated
        } else if pendingDeferredTrigger == nil {
            pendingDeferredTrigger = .appLaunch
            pendingDeferredPriority = priority
        }
        guard deferredPrewarmTask == nil else { return }
        deferredGeneration &+= 1
        let activeGen = deferredGeneration
        let pollInterval = deps.deferPollInterval
        let maxPolls = deps.maxDeferPolls
        deferredPrewarmTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.deferredGeneration == activeGen {
                    self.deferredPrewarmTask = nil
                    self.pendingDeferredTrigger = nil
                }
            }
            for _ in 0..<maxPolls {
                try? await Task.sleep(for: pollInterval)
                guard let self, !Task.isCancelled, self.deferredGeneration == activeGen, self.isAppActive else { return }
                guard !self.isRuntimeLoaded,
                      self.warmupTask == nil,
                      self.deps.isCohereInstalled() else {
                    return
                }
                let currentTrigger = self.pendingDeferredTrigger ?? trigger
                let currentPriority = self.pendingDeferredPriority
                if currentTrigger == .appLaunch {
                    guard !self.deps.isAppRuntimeWarmed(),
                          self.deps.isKeyboardSpeechWarmupRecorded(),
                          !self.deps.needsKeyboardLocalCleanupWarmup() else {
                        return
                    }
                } else if self.deps.isAppRuntimeWarmed() {
                    if !self.deps.isCohereDownloadBusy() {
                        self.prewarm(priority: currentPriority)
                    }
                    return
                }
                if !self.isANEContendedForColdPrewarm() {
                    self.prewarm(priority: currentPriority)
                    return
                }
            }
        }
    }

    private func beginBackgroundWorkIfNeeded() {
        let alreadyActive = backgroundTaskLock.withLock { $0 != .invalid }
        guard !alreadyActive else { return }
        let lock = backgroundTaskLock
        let endTask = deps.endBackgroundTask
        let newID = deps.beginBackgroundTask("ClearDictation.PronunciationWarmup") { @MainActor in
            let expiredID = lock.withLock { current -> UIBackgroundTaskIdentifier in
                let id = current
                current = .invalid
                return id
            }
            if expiredID != .invalid {
                endTask(expiredID)
            }
        }
        let superseded = backgroundTaskLock.withLock { current -> UIBackgroundTaskIdentifier in
            if current == .invalid {
                current = newID
                return .invalid
            }
            return newID
        }
        if superseded != .invalid {
            endTask(superseded)
        }
    }

    private func endBackgroundWork() {
        let activeID = backgroundTaskLock.withLock { current -> UIBackgroundTaskIdentifier in
            let id = current
            current = .invalid
            return id
        }
        guard activeID != .invalid else { return }
        deps.endBackgroundTask(activeID)
    }

    private func prewarm(priority: TaskPriority) {
        guard warmupTask == nil, !isRuntimeLoaded else { return }
        guard deps.isCohereInstalled() else { return }
        warmupGeneration &+= 1
        let activeGen = warmupGeneration
        let action = deps.prewarmAction
        warmupTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.warmupGeneration == activeGen {
                    self.warmupTask = nil
                }
            }
            do {
                try await action(priority)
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
    private static let transientXPCRetryDelay: Duration = .milliseconds(1500)
    private static let loadQueue = DispatchQueue(
        label: "wehbellc.ClearDictation.companionPronunciation.load",
        qos: .userInitiated
    )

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

        let loadGeneration = generation
        let isCold = !CompanionPronunciationWarmup.isAppRuntimeWarmed()
        let loadTask = Task.detached(priority: .userInitiated) { () throws -> CohereNanoRuntime in
            try Task.checkCancellation()
            if isCold {
                CohereNanoModelStore.setCompanionWarmupInProgress(true)
            }
            defer {
                if isCold {
                    CohereNanoModelStore.setCompanionWarmupInProgress(false)
                }
            }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                CompanionPronunciationWarmup.shared.updateLoadingState(isLoading: true, isCold: isCold)
            }
            try Task.checkCancellation()
            return try await Self.loadRuntimeOffCooperativePool(
                installed: installed,
                allowTransientXPCRetry: isCold
            )
        }
        inFlightLoad = loadTask

        do {
            let loaded = try await loadTask.value
            guard generation == loadGeneration else {
                throw CancellationError()
            }
            inFlightLoad = nil
            cachedCohere = loaded
            cachedInstalled = installed
            CompanionPronunciationWarmup.markAppRuntimeWarmed()
            await MainActor.run {
                CompanionPronunciationWarmup.shared.markLoadedState(true)
                CompanionPronunciationWarmup.shared.updateLoadingState(isLoading: false, isCold: false)
            }
            return loaded
        } catch {
            if generation == loadGeneration {
                inFlightLoad = nil
                await MainActor.run {
                    CompanionPronunciationWarmup.shared.updateLoadingState(isLoading: false, isCold: false)
                }
            }
            throw error
        }
    }

    private static func isTransientANECompilerXPCError(_ error: Error) -> Bool {
        func matches(_ nsError: NSError) -> Bool {
            nsError.domain == NSCocoaErrorDomain && (nsError.code == 4097 || nsError.code == 4099)
        }
        let nsError = error as NSError
        if matches(nsError) { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError, matches(underlying) {
            return true
        }
        return false
    }

    private static func loadRuntimeOffCooperativePool(
        installed: CohereNanoModelStore.Installed,
        allowTransientXPCRetry: Bool
    ) async throws -> CohereNanoRuntime {
        do {
            return try await loadRuntimeOnce(installed: installed)
        } catch {
            guard allowTransientXPCRetry,
                  !Task.isCancelled,
                  isTransientANECompilerXPCError(error) else {
                throw error
            }
            try await Task.sleep(for: transientXPCRetryDelay)
            try Task.checkCancellation()
            return try await loadRuntimeOnce(installed: installed)
        }
    }

    private static func loadRuntimeOnce(
        installed: CohereNanoModelStore.Installed
    ) async throws -> CohereNanoRuntime {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            loadQueue.async {
                do {
                    let runtime = try autoreleasepool {
                        try CohereNanoRuntime(installed: installed)
                    }
                    continuation.resume(returning: runtime)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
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
