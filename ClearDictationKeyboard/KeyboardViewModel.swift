import ClearDictationKit
import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class KeyboardViewModel {
    enum InsertionStatus: Equatable {
        case cleaned
        case onDeviceFallback
        case rawFallback
    }

    enum DictationState: Equatable {
        case idle
        case connecting(locked: Bool)
        case recording(startedAt: Date, locked: Bool)
        case transcribing
        case cleaningUp
        case inserted(InsertionStatus)
        case error(String)

        var isConnecting: Bool {
            if case .connecting = self { return true }
            return false
        }

        var isRecording: Bool {
            if case .recording = self { return true }
            return false
        }

        var isActiveCapture: Bool {
            isConnecting || isRecording
        }

        var isProcessing: Bool {
            switch self {
            case .transcribing, .cleaningUp:
                return true
            default:
                return false
            }
        }
    }

    enum SetupIssue: Equatable {
        case fullAccessRequired
        case cleanupUnavailable(detail: String)

        var badgeText: String {
            switch self {
            case .fullAccessRequired:
                return "Allow Full Access"
            case .cleanupUnavailable(let detail):
                return detail
            }
        }

        var guidanceText: String {
            switch self {
            case .fullAccessRequired:
                return "Settings → Clear Dictation → Keyboards → Allow Full Access"
            case .cleanupUnavailable(let detail):
                return "\(detail) — check Cleanup settings in Clear Dictation."
            }
        }

        var deepLinkURL: URL? {
            switch self {
            case .fullAccessRequired:
                URL(string: "cleardictation://setup")
            case .cleanupUnavailable:
                URL(string: "cleardictation://cleanup")
            }
        }
    }

    private static let quickTapLockThreshold: TimeInterval = 0.35
    private static let waveformBarCount = 24
    private static let staleTempAudioAge: TimeInterval = 300

    private(set) var state: DictationState = .idle
    private(set) var config: DictationConfig
    private(set) var hasFullAccess: Bool = false
    private(set) var appleCleanupUnavailableReason: String?
    private(set) var heldDictation: HeldDictation?
    private(set) var needsInputModeSwitchKey: Bool = true
    private(set) var isLandscape: Bool = false
    private(set) var lastInsertedText: String?
    private(set) var recentAudioLevels: [Float] = Array(repeating: 0.08, count: waveformBarCount)
    private(set) var canRetryLastCapture: Bool = false

    var canUndoLastDictation: Bool {
        guard let lastInsertedText, !lastInsertedText.isEmpty else { return false }
        return true
    }

    var setupIssue: SetupIssue? {
        if !hasFullAccess {
            return .fullAccessRequired
        }
        if let reason = appleCleanupUnavailableReason {
            return .cleanupUnavailable(detail: reason)
        }
        return nil
    }

    private static func modelLabel(for config: DictationConfig, usedOfflineFallback: Bool = false, cleanupMs: Int = 0) -> String {
        if usedOfflineFallback {
            return cleanupMs > 0 ? "Apple On-Device (Fallback)" : "Raw (On-Device)"
        }
        switch config.provider {
        case .applePrivateCloud:
            return "Apple Private Cloud"
        case .appleIntelligence:
            return "Apple On-Device"
        }
    }

    func selectStyle(_ style: DictationStyle) {
        cancelAutoStart()
        guard config.style != style else { return }
        var updated = settingsStore.loadConfig()
        updated.style = style
        settingsStore.saveConfig(updated)
        config = updated
        hasPrewarmedForAutoStart = false
        privateCloudCacheClearer()
        triggerImpact(.light)
    }

    private let settingsStore: DictationSettingsStore
    private let pipeline: DictationPipeline
    private let webCapture: any KeyboardAudioCapturing
    private let localTranscriber: (@Sendable (URL, DictationConfig) async throws -> String)?
    private let localTranscriberWithEngine: (@Sendable (URL, DictationConfig) async throws -> LocalTranscriptionOutput)?
    private let usesDefaultLocalSTTRunner: Bool
    private let localCleaner: (@Sendable (String, DictationConfig) async throws -> String)?
    private let privateCloudCleaner: (@Sendable (String, DictationConfig) async throws -> String)?
    private let privateCloudPrewarmer: @Sendable (DictationConfig) -> Void
    private let privateCloudCacheClearer: @Sendable () -> Void
    private let autoStartDelay: Duration

    @ObservationIgnored private var proxyProvider: (() -> UITextDocumentProxy?)?
    @ObservationIgnored private var advanceInputModeHandler: (() -> Void)?
    @ObservationIgnored private var handleInputModeListHandler: ((UIView, UIEvent) -> Void)?
    @ObservationIgnored private var openURLHandler: ((URL) -> Void)?

    @ObservationIgnored private var isKeyboardVisible = false
    @ObservationIgnored private var hasAutoStartedThisAppearance = false
    @ObservationIgnored private var hasPrewarmedForAutoStart = false
    @ObservationIgnored private var didSweepOrphanedAudio = false
    @ObservationIgnored private var sessionID: UInt64 = 0
    @ObservationIgnored private var isStartingCapture = false
    @ObservationIgnored private var pendingReleaseWhileStarting = false
    @ObservationIgnored private var activeRecordingStartedAt: Date?
    @ObservationIgnored private var retryableWavURL: URL?

    @ObservationIgnored private var autoStartTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var pipelineTask: Task<Void, Never>?
    @ObservationIgnored private var statusResetTask: Task<Void, Never>?

    @ObservationIgnored private var impactGenerators: [UIImpactFeedbackGenerator.FeedbackStyle: UIImpactFeedbackGenerator] = [:]
    @ObservationIgnored private lazy var notificationGenerator = UINotificationFeedbackGenerator()

    init(
        settingsStore: DictationSettingsStore = .shared,
        pipeline: DictationPipeline = DictationPipeline(),
        webCapture: any KeyboardAudioCapturing = KeyboardWebCapture(),
        localTranscriber: (@Sendable (URL, DictationConfig) async throws -> String)? = nil,
        localTranscriberWithEngine: (@Sendable (URL, DictationConfig) async throws -> LocalTranscriptionOutput)? = nil,
        localCleaner: (@Sendable (String, DictationConfig) async throws -> String)? = nil,
        privateCloudCleaner: (@Sendable (String, DictationConfig) async throws -> String)? = nil,
        privateCloudPrewarmer: @escaping @Sendable (DictationConfig) -> Void = { config in
            Task.detached(priority: .userInitiated) {
                ApplePrivateCloudCleaner.prewarm(config: config)
            }
        },
        privateCloudCacheClearer: @escaping @Sendable () -> Void = {
            ApplePrivateCloudCleaner.clearPrewarmedSession()
        },
        autoStartDelay: Duration = .milliseconds(20)
    ) {
        self.settingsStore = settingsStore
        self.pipeline = pipeline
        self.webCapture = webCapture
        self.localTranscriber = localTranscriber
        if let localTranscriberWithEngine {
            self.localTranscriberWithEngine = localTranscriberWithEngine
            self.usesDefaultLocalSTTRunner = false
        } else if localTranscriber == nil {
            self.localTranscriberWithEngine = { url, cfg in
                try await KeyboardLocalSTTRunner.shared.transcribeWithEngine(wavURL: url, config: cfg)
            }
            self.usesDefaultLocalSTTRunner = true
        } else {
            self.localTranscriberWithEngine = nil
            self.usesDefaultLocalSTTRunner = false
        }
        self.localCleaner = localCleaner
        self.privateCloudCleaner = privateCloudCleaner
        self.privateCloudPrewarmer = privateCloudPrewarmer
        self.privateCloudCacheClearer = privateCloudCacheClearer
        self.autoStartDelay = autoStartDelay
        self.config = settingsStore.loadConfig()
        self.heldDictation = settingsStore.loadHeldDictation()
    }

    // MARK: - Controller Wiring & Lifecycle

    func bind(
        proxyProvider: @escaping () -> UITextDocumentProxy?,
        advanceInputMode: @escaping () -> Void,
        handleInputModeList: @escaping (UIView, UIEvent) -> Void,
        openURL: @escaping (URL) -> Void
    ) {
        self.proxyProvider = proxyProvider
        self.advanceInputModeHandler = advanceInputMode
        self.handleInputModeListHandler = handleInputModeList
        self.openURLHandler = openURL
    }

    func handleAppear(
        hostView: UIView,
        hasFullAccess: Bool,
        needsInputModeSwitchKey: Bool
    ) {
        isKeyboardVisible = true
        hasAutoStartedThisAppearance = false
        hasPrewarmedForAutoStart = false
        autoStartTask?.cancel()
        autoStartTask = nil
        if self.hasFullAccess != hasFullAccess {
            self.hasFullAccess = hasFullAccess
        }
        if self.needsInputModeSwitchKey != needsInputModeSwitchKey {
            self.needsInputModeSwitchKey = needsInputModeSwitchKey
        }
        refreshEnvironment()
        // When auto-start is enabled, begin PCC prewarm immediately on keyboard appear so enclave
        // KV-cache prefill overlaps with keyboard animation and microphone spin-up (~150-250 ms head start).
        if config.autoStartOnOpen,
           setupIssue == nil,
           heldDictation == nil,
           config.provider == .applePrivateCloud {
            hasPrewarmedForAutoStart = true
            privateCloudPrewarmer(config)
        }
        webCapture.attach(to: hostView)
        // Sequence warmups so WKWebView settles before Cohere Nano measures memory headroom.
        // Skip loading during active capture/processing (e.g. auto-start) so Core ML doesn't
        // spike RAM concurrently with getUserMedia + AudioWorklet + PCC; it warms once idle.
        let engine = config.transcriptionEngine
        webCapture.prewarmIfPermitted(hasFullAccess: hasFullAccess) { [weak self] in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self,
                      !Task.isCancelled,
                      self.isKeyboardVisible,
                      self.hasFullAccess,
                      !self.state.isActiveCapture,
                      !self.state.isProcessing else { return }
                KeyboardLocalSTTRunner.shared.warmUpIfNeeded(for: engine)
            }
        }
        sweepOrphanedTempAudioOnce()
    }

    func handleDidAppear() {
        guard isKeyboardVisible, !hasAutoStartedThisAppearance else { return }
        // Don't hijack the screen if a held dictation is waiting for one-tap paste.
        guard config.autoStartOnOpen, setupIssue == nil, heldDictation == nil else { return }
        switch state {
        case .idle, .inserted:
            break
        default:
            return
        }

        autoStartTask?.cancel()
        autoStartTask = Task { @MainActor [weak self] in
            // Brief 1-frame settle so the keyboard window finishes presenting; startCapture() awaits WKWebView readiness.
            try? await Task.sleep(for: self?.autoStartDelay ?? .milliseconds(20))
            guard let self, !Task.isCancelled else { return }
            guard self.isKeyboardVisible,
                  !self.hasAutoStartedThisAppearance,
                  self.config.autoStartOnOpen,
                  self.setupIssue == nil,
                  self.heldDictation == nil else { return }
            switch self.state {
            case .idle, .inserted:
                self.hasAutoStartedThisAppearance = true
                self.startRecording(locked: true)
            default:
                break
            }
        }
    }

    func handleInputModeSwitchKeyChanged(_ needsSwitchKey: Bool) {
        if needsInputModeSwitchKey != needsSwitchKey {
            needsInputModeSwitchKey = needsSwitchKey
        }
    }

    func handleLayoutMetricsChanged(needsInputModeSwitchKey needsSwitchKey: Bool, isLandscape landscape: Bool) {
        if needsInputModeSwitchKey != needsSwitchKey {
            needsInputModeSwitchKey = needsSwitchKey
        }
        if isLandscape != landscape {
            isLandscape = landscape
        }
    }

    func handleTextDidChange() {
        guard let expected = lastInsertedText else { return }
        guard let before = proxyProvider?()?.documentContextBeforeInput else {
            return
        }
        if !Self.contextMatchesInsertedTail(before: before, inserted: expected) {
            lastInsertedText = nil
        }
    }

    func handleDisappear() {
        isKeyboardVisible = false
        hasAutoStartedThisAppearance = false
        hasPrewarmedForAutoStart = false
        autoStartTask?.cancel()
        autoStartTask = nil
        // Do not cancel an in-flight Core ML warm-up on normal dismiss (matches Hex):
        // MLModel loading is non-interruptible and letting it finish prevents redundant cold loads.
        // Mark the dismissal cleanly so routine OS background termination isn't miscounted as OOM.
        KeyboardLocalSTTRunner.shared.handleDisappear()
        // If actively connecting or recording when keyboard dismisses, release the mic cleanly.
        // If already transcribing/cleaning up, let pipelineTask finish so it saves HeldDictation!
        if state.isActiveCapture {
            cancelActiveRecording()
        }
    }

    func handleMemoryWarning() {
        KeyboardLocalSTTRunner.shared.handleMemoryWarning()
        hasPrewarmedForAutoStart = false
        privateCloudCacheClearer()
        if !state.isActiveCapture && !webCapture.isBusy {
            webCapture.teardown()
        }
    }

    func teardown() {
        isKeyboardVisible = false
        hasAutoStartedThisAppearance = false
        hasPrewarmedForAutoStart = false
        autoStartTask?.cancel()
        autoStartTask = nil
        startTask?.cancel()
        startTask = nil
        pipelineTask?.cancel()
        pipelineTask = nil
        statusResetTask?.cancel()
        statusResetTask = nil
        privateCloudCacheClearer()
        if usesDefaultLocalSTTRunner {
            KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
        }
        clearRetryableAudio()
        webCapture.teardown()
    }

    func refreshEnvironment() {
        let latestConfig = settingsStore.loadConfig()
        if config != latestConfig {
            config = latestConfig
        }
        var appleUnavailable: String? = nil
        switch latestConfig.provider {
        case .applePrivateCloud:
            let status = ApplePrivateCloudCleaner.availability()
            // Only block on permanent eligibility/OS issues; offline or quota falls back cleanly.
            if case .deviceNotEligible = status {
                appleUnavailable = status.shortStatus
            } else if case .requiresIOS27 = status {
                appleUnavailable = status.shortStatus
            }
        case .appleIntelligence:
            let status = AppleOnDeviceCleaner.availability()
            if !status.isAvailable {
                appleUnavailable = status.shortStatus
            }
        }
        if appleCleanupUnavailableReason != appleUnavailable {
            appleCleanupUnavailableReason = appleUnavailable
        }
        let latestHeld = settingsStore.loadHeldDictation()
        if heldDictation != latestHeld {
            heldDictation = latestHeld
        }
    }

    private func cancelAutoStart() {
        autoStartTask?.cancel()
        autoStartTask = nil
        hasAutoStartedThisAppearance = true
    }

    private func sweepOrphanedTempAudioOnce() {
        guard !didSweepOrphanedAudio else { return }
        didSweepOrphanedAudio = true
        let maxAge = Self.staleTempAudioAge
        let activeRetryURL = retryableWavURL
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let tmpDir = fm.temporaryDirectory
            guard let files = try? fm.contentsOfDirectory(
                at: tmpDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            let cutoff = Date().addingTimeInterval(-maxAge)
            for file in files {
                let name = file.lastPathComponent
                guard name.hasPrefix("cleardictation-"), name.hasSuffix(".wav") else { continue }
                if file == activeRetryURL { continue }
                let modDate = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if modDate < cutoff {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    // MARK: - Dictation Controls

    func beginHoldToTalk() {
        cancelAutoStart()
        refreshEnvironment()
        guard ensureReadyForDictation() else { return }

        switch state {
        case .idle, .inserted, .error:
            startRecording(locked: false)
        case .connecting, .recording, .transcribing, .cleaningUp:
            break
        }
    }

    func endHoldToTalk() {
        let elapsed = activeRecordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0

        switch state {
        case .connecting(let locked):
            guard !locked else { return }
            if elapsed < Self.quickTapLockThreshold {
                // Quick tap seamlessly transitions into Hands-Free mode while mic warms up.
                pendingReleaseWhileStarting = false
                state = .connecting(locked: true)
                triggerImpact(.medium)
            } else {
                // User held and released before hardware mic went live; cancel cleanly instead of sending silence.
                cancelActiveRecording()
                showTransientError("Hold until mic is ready", duration: 2.0)
            }

        case .recording(let startedAt, let locked):
            guard !locked else { return }
            if elapsed < Self.quickTapLockThreshold {
                // Quick tap seamlessly transitions into Hands-Free recording instead of erroring.
                pendingReleaseWhileStarting = false
                state = .recording(startedAt: startedAt, locked: true)
                triggerImpact(.medium)
                return
            }

            if isStartingCapture {
                pendingReleaseWhileStarting = true
                return
            }

            stopAndTranscribe()

        default:
            break
        }
    }

    /// Explicitly stops an active recording (whether locked or unlocked) and starts transcription.
    func finishRecording() {
        cancelAutoStart()
        switch state {
        case .connecting:
            cancelActiveRecording()
            triggerImpact(.light)
        case .recording:
            if isStartingCapture {
                cancelActiveRecording()
            } else {
                stopAndTranscribe()
            }
        default:
            break
        }
    }

    func toggleHandsFreeLock() {
        cancelAutoStart()
        switch state {
        case .connecting(let locked):
            if locked {
                cancelActiveRecording()
                triggerImpact(.light)
            } else {
                pendingReleaseWhileStarting = false
                state = .connecting(locked: true)
                triggerImpact(.medium)
            }

        case .recording(let startedAt, let locked):
            if locked {
                if isStartingCapture {
                    cancelActiveRecording()
                } else {
                    stopAndTranscribe()
                }
            } else {
                pendingReleaseWhileStarting = false
                state = .recording(startedAt: startedAt, locked: true)
                triggerImpact(.medium)
            }

        case .idle, .inserted, .error:
            refreshEnvironment()
            guard ensureReadyForDictation() else { return }
            startRecording(locked: true)

        case .transcribing, .cleaningUp:
            break
        }
    }

    func cancelActiveOperation() {
        cancelAutoStart()
        statusResetTask?.cancel()
        statusResetTask = nil
        clearRetryableAudio()

        if state.isActiveCapture {
            cancelActiveRecording()
            triggerImpact(.light)
        } else if state.isProcessing {
            sessionID &+= 1
            pipelineTask?.cancel()
            pipelineTask = nil
            if usesDefaultLocalSTTRunner {
                KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
            }
            if webCapture.isBusy {
                webCapture.cancelCapture()
            }
            state = .idle
            triggerImpact(.light)
        }
    }

    func dismissError() {
        if case .error = state {
            statusResetTask?.cancel()
            statusResetTask = nil
            clearRetryableAudio()
            state = .idle
        }
    }

    func retryLastDictation() {
        guard let wavURL = retryableWavURL else { return }
        guard FileManager.default.fileExists(atPath: wavURL.path) else {
            clearRetryableAudio()
            showTransientError("Recording expired — please speak again", duration: 2.5)
            return
        }

        refreshEnvironment()
        guard ensureReadyForDictation() else { return }

        statusResetTask?.cancel()
        statusResetTask = nil
        sessionID &+= 1
        let currentSession = sessionID
        state = .transcribing
        triggerImpact(.light)

        let activeConfig = config
        runPipeline(wavURL: wavURL, config: activeConfig, sessionID: currentSession)
    }

    func openCompanionSettings() {
        if let issue = setupIssue {
            if !hasFullAccess {
                // iOS blocks extensionContext.open(_:) when Allow Full Access is off;
                // show inline Settings instructions so tapping still gives clear guidance.
                triggerNotification(.warning)
                showTransientError(issue.guidanceText, duration: 5.5)
                return
            }
            if let url = issue.deepLinkURL {
                openURLHandler?(url)
                return
            }
        }
        guard let url = URL(string: "cleardictation://cleanup") else { return }
        openURLHandler?(url)
    }

    // MARK: - Held Dictation Recovery

    func insertHeldDictation() {
        cancelAutoStart()
        guard let held = heldDictation else { return }
        let trimmed = held.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            settingsStore.clearHeldDictation()
            heldDictation = nil
            return
        }
        guard let inserted = insertFormattedText(trimmed) else { return }
        settingsStore.clearHeldDictation()
        heldDictation = nil
        lastInsertedText = inserted
        triggerNotification(.success)
        showInsertedStatus(.cleaned)
    }

    func dismissHeldDictation() {
        cancelAutoStart()
        settingsStore.clearHeldDictation()
        heldDictation = nil
        triggerImpact(.light)
    }

    // MARK: - Utility Keys

    func undoLastDictation() {
        cancelAutoStart()
        guard let inserted = lastInsertedText, !inserted.isEmpty, let proxy = proxyProvider?() else { return }
        lastInsertedText = nil

        // Match against trailing line/suffix because iOS `documentContextBeforeInput` stops at `\n`
        // and truncates long contexts.
        guard let before = proxy.documentContextBeforeInput,
              Self.contextMatchesInsertedTail(before: before, inserted: inserted) else {
            return
        }

        for _ in 0..<inserted.count {
            proxy.deleteBackward()
        }
        if case .inserted = state {
            statusResetTask?.cancel()
            statusResetTask = nil
            state = .idle
        }
        triggerImpact(.light)
    }

    func insertSpace() {
        cancelAutoStart()
        lastInsertedText = nil
        proxyProvider?()?.insertText(" ")
        triggerImpact(.light)
    }

    func insertReturn() {
        cancelAutoStart()
        lastInsertedText = nil
        proxyProvider?()?.insertText("\n")
        triggerImpact(.light)
    }

    func deleteBackward(withHaptic: Bool = true) {
        cancelAutoStart()
        lastInsertedText = nil
        proxyProvider?()?.deleteBackward()
        if withHaptic {
            triggerImpact(.light)
        }
    }

    private static func contextMatchesInsertedTail(before: String, inserted: String) -> Bool {
        let expectedTail = inserted.split(separator: "\n", omittingEmptySubsequences: false)
            .last
            .map(String.init) ?? inserted
        if expectedTail.isEmpty {
            return before.isEmpty
        }
        if before.hasSuffix(expectedTail) {
            return true
        }
        // Host fields may truncate long contexts to a shorter suffix of the current line.
        if !before.isEmpty && before.count < expectedTail.count && expectedTail.hasSuffix(before) {
            return true
        }
        return false
    }

    func advanceToNextInputMode() {
        autoStartTask?.cancel()
        autoStartTask = nil
        advanceInputModeHandler?()
    }

    func handleInputModeList(from view: UIView, with event: UIEvent) {
        cancelAutoStart()
        if let handler = handleInputModeListHandler {
            handler(view, event)
        } else {
            advanceInputModeHandler?()
        }
    }

    // MARK: - Smart Spacing

    static func formattedInsertion(for text: String, contextBeforeInput: String?) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard let before = contextBeforeInput, let lastChar = before.last else {
            return trimmed
        }
        let openingBrackets: Set<Character> = ["(", "[", "{", "“", "‘", "«"]
        if lastChar.isWhitespace || lastChar.isNewline || openingBrackets.contains(lastChar) {
            return trimmed
        }
        return " " + trimmed
    }

    // MARK: - Private Recording & Pipeline Flow

    private func ensureReadyForDictation() -> Bool {
        guard let issue = setupIssue else { return true }
        triggerNotification(.warning)
        showTransientError(issue.badgeText, duration: 3.0)
        return false
    }

    private func startRecording(locked: Bool) {
        statusResetTask?.cancel()
        statusResetTask = nil
        startTask?.cancel()
        clearRetryableAudio()
        recentAudioLevels = Array(repeating: 0.08, count: Self.waveformBarCount)

        sessionID &+= 1
        let currentSession = sessionID
        activeRecordingStartedAt = Date()
        isStartingCapture = true
        pendingReleaseWhileStarting = false

        state = .connecting(locked: locked)
        triggerImpact(.soft)

        let activeConfig = config
        let alreadyPrewarmed = hasPrewarmedForAutoStart
        hasPrewarmedForAutoStart = false
        if activeConfig.provider == .applePrivateCloud && !alreadyPrewarmed {
            // Overlap PCC server KV-cache prefill with mic spin-up and speech capture.
            privateCloudPrewarmer(activeConfig)
        }
        let voiceIsolation = activeConfig.voiceIsolation
        let useLiveTranscription = usesDefaultLocalSTTRunner
        if useLiveTranscription {
            KeyboardLocalSTTRunner.shared.beginLiveTranscription(config: activeConfig)
        }

        let pcmChunkHandler: (@MainActor (Data, Double) -> Void)? = if useLiveTranscription {
            { [weak self] pcmData, sampleRate in
                guard let self, self.sessionID == currentSession else { return }
                KeyboardLocalSTTRunner.shared.appendLivePCM16(pcmData, sampleRate: sampleRate)
            }
        } else {
            nil
        }

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.webCapture.startCapture(
                    voiceIsolation: voiceIsolation,
                    onLive: { [weak self] in
                        guard let self, self.sessionID == currentSession else { return }
                        guard case .connecting(let currentLocked) = self.state else { return }
                        self.state = .recording(startedAt: Date(), locked: currentLocked)
                        // Crisp tactile "Go!" cue the instant CoreAudio begins delivering real frames.
                        self.triggerImpact(.rigid)
                    },
                    onLevel: { [weak self] peak in
                        guard let self, self.sessionID == currentSession else { return }
                        if case .recording = self.state {
                            let barHeight = min(1.0, max(0.08, pow(peak, 0.65)))
                            var updated = self.recentAudioLevels
                            if !updated.isEmpty {
                                updated.removeFirst()
                            }
                            updated.append(barHeight)
                            self.recentAudioLevels = updated
                        }
                    },
                    onError: { [weak self] message in
                        guard let self, self.sessionID == currentSession else { return }
                        self.isStartingCapture = false
                        self.pendingReleaseWhileStarting = false
                        self.activeRecordingStartedAt = nil
                        if self.usesDefaultLocalSTTRunner {
                            KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                        }
                        self.triggerNotification(.error)
                        self.showTransientError(message, duration: 4.0)
                    },
                    onPCMChunk: pcmChunkHandler
                )

                guard self.sessionID == currentSession else { return }
                self.isStartingCapture = false

                if self.pendingReleaseWhileStarting,
                   case .recording(_, let isLocked) = self.state,
                   !isLocked {
                    self.pendingReleaseWhileStarting = false
                    self.stopAndTranscribe()
                }
            } catch {
                guard self.sessionID == currentSession else { return }
                self.isStartingCapture = false
                self.pendingReleaseWhileStarting = false
                self.activeRecordingStartedAt = nil
                if self.usesDefaultLocalSTTRunner {
                    KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                }

                if let captureError = error as? KeyboardWebCapture.CaptureError,
                   case .cancelled = captureError {
                    if self.state.isActiveCapture {
                        self.state = .idle
                    }
                    return
                }
                self.triggerNotification(.error)
                self.showTransientError(error.localizedDescription, duration: 4.0)
            }
        }
    }

    private func cancelActiveRecording() {
        sessionID &+= 1
        startTask?.cancel()
        startTask = nil
        isStartingCapture = false
        pendingReleaseWhileStarting = false
        activeRecordingStartedAt = nil
        if usesDefaultLocalSTTRunner {
            KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
        }
        webCapture.cancelCapture()
        state = .idle
    }

    private func stopAndTranscribe() {
        guard state.isRecording else { return }

        let currentSession = sessionID
        activeRecordingStartedAt = nil
        isStartingCapture = false
        pendingReleaseWhileStarting = false

        state = .transcribing
        triggerImpact(.light)

        refreshEnvironment()
        let activeConfig = config

        pipelineTask?.cancel()
        pipelineTask = Task { @MainActor [weak self] in
            guard let self else { return }

            guard let captureResult = await self.webCapture.stopCapture() else {
                guard self.sessionID == currentSession else { return }
                if self.usesDefaultLocalSTTRunner {
                    KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                }
                self.state = .idle
                return
            }

            guard self.sessionID == currentSession, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: captureResult.wavURL)
                return
            }

            guard captureResult.frames > 0, captureResult.durationSeconds >= 0.2 else {
                if self.usesDefaultLocalSTTRunner {
                    KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                }
                try? FileManager.default.removeItem(at: captureResult.wavURL)
                self.showTransientError("Hold a little longer to speak", duration: 2.2)
                return
            }

            self.retryableWavURL = captureResult.wavURL
            self.canRetryLastCapture = true
            self.runPipeline(
                wavURL: captureResult.wavURL,
                config: activeConfig,
                sessionID: currentSession
            )
        }
    }

    private func runPipeline(
        wavURL: URL,
        config activeConfig: DictationConfig,
        sessionID currentSession: UInt64
    ) {
        pipelineTask?.cancel()
        pipelineTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                let result = try await self.pipeline.run(
                    wavURL: wavURL,
                    config: activeConfig,
                    onStage: { [weak self] stage in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.sessionID == currentSession,
                                  self.state.isProcessing else { return }
                            switch stage {
                            case .transcribing:
                                self.state = .transcribing
                            case .cleaningUp:
                                self.state = .cleaningUp
                            }
                        }
                    },
                    localTranscriber: self.localTranscriber,
                    localTranscriberWithEngine: self.localTranscriberWithEngine,
                    localCleaner: self.localCleaner,
                    privateCloudCleaner: self.privateCloudCleaner
                )

                guard self.sessionID == currentSession, !Task.isCancelled else { return }
                self.pipelineTask = nil

                // Audio succeeded — remove temp WAV file now.
                self.clearRetryableAudio()

                let cleaned = result.cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else {
                    self.showTransientError("No speech detected", duration: 2.5)
                    return
                }

                if activeConfig.saveHistory {
                    let historyItem = DictationHistoryItem(
                        id: UUID(),
                        createdAt: Date(),
                        rawTranscript: result.rawTranscript,
                        cleanedText: cleaned,
                        transcriptionEngine: result.transcriptionEngine,
                        provider: activeConfig.provider,
                        model: Self.modelLabel(
                            for: activeConfig,
                            usedOfflineFallback: result.usedOfflineFallback,
                            cleanupMs: result.cleanupMs
                        ),
                        transcriptionMs: result.transcriptionMs,
                        cleanupMs: result.cleanupMs,
                        cachedInputTokens: result.cachedInputTokens
                    )
                    self.settingsStore.appendHistory(historyItem)
                }

                if self.isKeyboardVisible, self.proxyProvider?() != nil {
                    let inserted = self.insertFormattedText(cleaned)
                    self.lastInsertedText = inserted
                    self.triggerNotification(.success)
                    let status: InsertionStatus
                    if result.usedOfflineFallback {
                        if result.cleanupMs == 0 || result.cleanedText == result.rawTranscript {
                            status = .rawFallback
                        } else {
                            status = .onDeviceFallback
                        }
                    } else {
                        status = .cleaned
                    }
                    self.showInsertedStatus(status)
                    // Now that capture & pipeline are idle, warm Cohere Nano if deferred during auto-start.
                    KeyboardLocalSTTRunner.shared.warmUpIfNeeded(for: activeConfig.transcriptionEngine)
                } else {
                    // Keyboard dismissed mid-flight: preserve cleaned text for one-tap recovery next time.
                    self.heldDictation = self.settingsStore.saveHeldDictation(cleaned)
                    self.state = .idle
                }
            } catch is CancellationError {
                if self.sessionID == currentSession {
                    if self.usesDefaultLocalSTTRunner {
                        KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                    }
                    self.pipelineTask = nil
                }
            } catch {
                guard self.sessionID == currentSession, !Task.isCancelled else { return }
                if self.usesDefaultLocalSTTRunner {
                    KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                }
                self.pipelineTask = nil
                self.triggerNotification(.error)
                // Keep retryableWavURL on network/API errors so user can tap Retry without re-speaking.
                let isRetryable = Self.isRetryableError(error)
                if !isRetryable {
                    self.clearRetryableAudio()
                }
                self.showTransientError(
                    Self.userFriendlyError(error),
                    duration: isRetryable ? 8.0 : 4.5
                )
            }
        }
    }

    private func clearRetryableAudio() {
        if let url = retryableWavURL {
            try? FileManager.default.removeItem(at: url)
            retryableWavURL = nil
        }
        if canRetryLastCapture {
            canRetryLastCapture = false
        }
    }

    @discardableResult
    private func insertFormattedText(_ text: String) -> String? {
        guard let proxy = proxyProvider?() else { return nil }
        let formatted = Self.formattedInsertion(for: text, contextBeforeInput: proxy.documentContextBeforeInput)
        guard !formatted.isEmpty else { return nil }
        proxy.insertText(formatted)
        return formatted
    }

    private func showInsertedStatus(_ status: InsertionStatus) {
        statusResetTask?.cancel()
        state = .inserted(status)
        statusResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard let self, !Task.isCancelled else { return }
            if case .inserted = self.state {
                self.state = .idle
            }
        }
    }

    private func showTransientError(_ message: String, duration: TimeInterval = 3.2) {
        statusResetTask?.cancel()
        state = .error(message)
        statusResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            if case .error = self.state {
                self.clearRetryableAudio()
                self.state = .idle
            }
        }
    }

    private static func isRetryableError(_ error: Error) -> Bool {
        if let sttError = error as? AppleOnDeviceTranscriberError {
            switch sttError {
            case .unavailableOnPlatform, .unsupportedLanguage:
                return false
            case .assetInstallFailed, .timedOut:
                return true
            }
        }
        if let pccError = error as? ApplePrivateCloudCleanupError {
            if case .unavailable = pccError {
                return false
            }
            return true
        }
        if let appleError = error as? AppleOnDeviceCleanupError {
            if case .unavailable = appleError {
                return false
            }
            return true
        }
        if let pipelineError = error as? DictationPipelineError {
            switch pipelineError {
            case .emptyAudio, .emptyTranscript:
                return false
            }
        }
        return true
    }

    private static func userFriendlyError(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "No internet connection"
            case .timedOut:
                return "Request timed out"
            default:
                break
            }
        }
        if let pccError = error as? ApplePrivateCloudCleanupError {
            switch pccError {
            case .unavailable(let status):
                return status.shortStatus
            case .recoverableFallback(let reason):
                return reason
            }
        }
        if let appleError = error as? AppleOnDeviceCleanupError {
            switch appleError {
            case .unavailable(let status):
                return status.shortStatus
            case .recoverableFallback(let reason):
                return reason
            }
        }
        if let pipelineError = error as? DictationPipelineError {
            switch pipelineError {
            case .emptyAudio:
                return "No audio captured — try again"
            case .emptyTranscript:
                return "No speech detected"
            }
        }
        return error.localizedDescription
    }

    // MARK: - Haptics

    private func triggerImpact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard config.hapticsEnabled else { return }
        let generator: UIImpactFeedbackGenerator
        if let cached = impactGenerators[style] {
            generator = cached
        } else {
            generator = UIImpactFeedbackGenerator(style: style)
            impactGenerators[style] = generator
        }
        generator.impactOccurred()
        generator.prepare()
    }

    private func triggerNotification(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard config.hapticsEnabled else { return }
        notificationGenerator.notificationOccurred(type)
        notificationGenerator.prepare()
    }
}
