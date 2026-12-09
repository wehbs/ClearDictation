import ClearDictationKit
import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class KeyboardViewModel {
    enum DictationState: Equatable {
        case idle
        case connecting(locked: Bool)
        case recording(startedAt: Date, locked: Bool, level: Float)
        case transcribing
        case cleaningUp
        case inserted(preview: String)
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

        var isLockedRecording: Bool {
            if case .recording(_, let locked, _) = self { return locked }
            return false
        }

        var isLockedCapture: Bool {
            switch self {
            case .connecting(let locked):
                return locked
            case .recording(_, let locked, _):
                return locked
            default:
                return false
            }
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
        case missingAPIKeys(requiredKeys: String)

        var badgeText: String {
            switch self {
            case .fullAccessRequired:
                return "Allow Full Access"
            case .missingAPIKeys:
                return "API Keys Needed"
            }
        }

        var guidanceText: String {
            switch self {
            case .fullAccessRequired:
                return "Enable Allow Full Access in Settings → Keyboards → Clear Dictation for mic & network."
            case .missingAPIKeys(let requiredKeys):
                return "Tap to open Clear Dictation and add your \(requiredKeys) API key."
            }
        }
    }

    private static let quickTapLockThreshold: TimeInterval = 0.35
    private static let waveformBarCount = 24

    private(set) var state: DictationState = .idle
    private(set) var config: DictationConfig
    private(set) var hasFullAccess: Bool = false
    private(set) var isAPIReady: Bool = false
    private(set) var heldDictation: HeldDictation?
    private(set) var needsInputModeSwitchKey: Bool = true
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
        if !isAPIReady {
            let needed = APIKeys().missingKeyDescription(for: config) ?? config.provider.displayName
            return .missingAPIKeys(requiredKeys: needed)
        }
        return nil
    }

    var isReadyToDictate: Bool {
        setupIssue == nil
    }

    var activeModelDisplay: String {
        if config.provider == .applePrivateCloud {
            return "Apple Private Cloud"
        }
        if config.provider == .appleIntelligence {
            return "Apple On-Device"
        }
        let configured = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? config.provider.defaultModel : configured
    }

    var providerBadgeText: String {
        if config.provider == .applePrivateCloud {
            return "Apple Private Cloud"
        }
        if config.provider == .appleIntelligence {
            return "Apple On-Device"
        }
        return "\(config.provider.displayName) · \(activeModelDisplay)"
    }

    var activeStyleName: String {
        config.style.displayName
    }

    func cycleStyle() {
        let styles = DictationStyle.allCases
        guard let idx = styles.firstIndex(of: config.style) else { return }
        selectStyle(styles[(idx + 1) % styles.count])
    }

    func selectStyle(_ style: DictationStyle) {
        var updated = settingsStore.loadConfig()
        updated.style = style
        settingsStore.saveConfig(updated)
        config = updated
        triggerImpact(.light)
    }

    private let settingsStore: DictationSettingsStore
    private let keychain: SharedKeychain
    private let pipeline: DictationPipeline
    private let webCapture: KeyboardWebCapture

    private var proxyProvider: (() -> UITextDocumentProxy?)?
    private var advanceInputModeHandler: (() -> Void)?
    private var openURLHandler: ((URL) -> Void)?

    private var isKeyboardVisible = false
    private var hasAutoStartedThisAppearance = false
    private var sessionID: UInt64 = 0
    private var isStartingCapture = false
    private var pendingReleaseWhileStarting = false
    private var activeRecordingStartedAt: Date?
    private var retryableWavURL: URL?

    private var autoStartTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var pipelineTask: Task<Void, Never>?
    private var statusResetTask: Task<Void, Never>?

    init(
        settingsStore: DictationSettingsStore = .shared,
        keychain: SharedKeychain = .shared,
        pipeline: DictationPipeline = DictationPipeline(),
        webCapture: KeyboardWebCapture = KeyboardWebCapture()
    ) {
        self.settingsStore = settingsStore
        self.keychain = keychain
        self.pipeline = pipeline
        self.webCapture = webCapture
        self.config = settingsStore.loadConfig()
        self.heldDictation = settingsStore.loadHeldDictation()
    }

    // MARK: - Controller Wiring & Lifecycle

    func bind(
        proxyProvider: @escaping () -> UITextDocumentProxy?,
        advanceInputMode: @escaping () -> Void,
        openURL: @escaping (URL) -> Void
    ) {
        self.proxyProvider = proxyProvider
        self.advanceInputModeHandler = advanceInputMode
        self.openURLHandler = openURL
    }

    func handleAppear(
        hostView: UIView,
        hasFullAccess: Bool,
        needsInputModeSwitchKey: Bool
    ) {
        isKeyboardVisible = true
        hasAutoStartedThisAppearance = false
        autoStartTask?.cancel()
        autoStartTask = nil
        self.hasFullAccess = hasFullAccess
        self.needsInputModeSwitchKey = needsInputModeSwitchKey
        refreshEnvironment()
        webCapture.attach(to: hostView)
        webCapture.prewarmIfPermitted(hasFullAccess: hasFullAccess)
        KeyboardLocalSTTRunner.shared.warmUpIfNeeded(for: config.transcriptionEngine)
    }

    func handleDidAppear() {
        guard isKeyboardVisible, !hasAutoStartedThisAppearance else { return }
        refreshEnvironment()
        guard config.autoStartOnOpen, setupIssue == nil else { return }
        switch state {
        case .idle, .inserted:
            break
        default:
            return
        }

        autoStartTask?.cancel()
        autoStartTask = Task { @MainActor [weak self] in
            // Let the keyboard window & prewarmed WKWebView settle before opening the mic.
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            guard self.isKeyboardVisible,
                  !self.hasAutoStartedThisAppearance,
                  self.config.autoStartOnOpen,
                  self.setupIssue == nil else { return }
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
        needsInputModeSwitchKey = needsSwitchKey
    }

    func handleTextDidChange() {
        guard let expected = lastInsertedText else { return }
        guard let before = proxyProvider?()?.documentContextBeforeInput,
              before.hasSuffix(expected) else {
            lastInsertedText = nil
            return
        }
    }

    func handleDisappear() {
        isKeyboardVisible = false
        hasAutoStartedThisAppearance = false
        autoStartTask?.cancel()
        autoStartTask = nil
        // If actively connecting or recording when keyboard dismisses, release the mic cleanly.
        // If already transcribing/cleaning up, let pipelineTask finish so it saves HeldDictation!
        if state.isActiveCapture {
            cancelActiveRecording()
        }
    }

    func handleMemoryWarning() {
        KeyboardLocalSTTRunner.shared.handleMemoryWarning()
        if !state.isActiveCapture {
            webCapture.teardown()
        }
    }

    func teardown() {
        isKeyboardVisible = false
        hasAutoStartedThisAppearance = false
        autoStartTask?.cancel()
        autoStartTask = nil
        startTask?.cancel()
        startTask = nil
        statusResetTask?.cancel()
        statusResetTask = nil
        clearRetryableAudio()
        webCapture.teardown()
    }

    func refreshEnvironment() {
        let latestConfig = settingsStore.loadConfig()
        config = latestConfig
        let keys = keychain.loadKeys()
        isAPIReady = keys.isReady(for: latestConfig)
        heldDictation = settingsStore.loadHeldDictation()
    }

    // MARK: - Dictation Controls

    func beginHoldToTalk() {
        autoStartTask?.cancel()
        autoStartTask = nil
        hasAutoStartedThisAppearance = true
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

        case .recording(let startedAt, let locked, let level):
            guard !locked else { return }
            if elapsed < Self.quickTapLockThreshold {
                // Quick tap seamlessly transitions into Hands-Free recording instead of erroring.
                pendingReleaseWhileStarting = false
                state = .recording(startedAt: startedAt, locked: true, level: level)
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

    func toggleHandsFreeLock() {
        autoStartTask?.cancel()
        autoStartTask = nil
        hasAutoStartedThisAppearance = true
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

        case .recording(let startedAt, let locked, let level):
            if locked {
                if isStartingCapture {
                    cancelActiveRecording()
                } else {
                    stopAndTranscribe()
                }
            } else {
                pendingReleaseWhileStarting = false
                state = .recording(startedAt: startedAt, locked: true, level: level)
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
        autoStartTask?.cancel()
        autoStartTask = nil
        hasAutoStartedThisAppearance = true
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
            state = .idle
            triggerImpact(.light)
        }
    }

    func dismissError() {
        if case .error = state {
            statusResetTask?.cancel()
            statusResetTask = nil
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
        let keys = keychain.loadKeys()
        runPipeline(wavURL: wavURL, config: activeConfig, keys: keys, sessionID: currentSession)
    }

    func openCompanionSettings() {
        guard let url = URL(string: "cleardictation://settings") else { return }
        openURLHandler?(url)
    }

    // MARK: - Held Dictation Recovery

    func insertHeldDictation() {
        guard let held = heldDictation else { return }
        let inserted = insertFormattedText(held.text)
        settingsStore.clearHeldDictation()
        heldDictation = nil

        guard let inserted else { return }
        lastInsertedText = inserted
        triggerNotification(.success)
        showInsertedPreview(held.text)
    }

    func dismissHeldDictation() {
        settingsStore.clearHeldDictation()
        heldDictation = nil
        triggerImpact(.light)
    }

    // MARK: - Utility Keys

    func undoLastDictation() {
        guard let inserted = lastInsertedText, !inserted.isEmpty, let proxy = proxyProvider?() else { return }
        lastInsertedText = nil

        // Only delete if the cursor is still immediately after the inserted dictation.
        guard let before = proxy.documentContextBeforeInput, before.hasSuffix(inserted) else {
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
        lastInsertedText = nil
        proxyProvider?()?.insertText(" ")
        triggerImpact(.light)
    }

    func insertReturn() {
        lastInsertedText = nil
        proxyProvider?()?.insertText("\n")
        triggerImpact(.light)
    }

    func deleteBackward(withHaptic: Bool = true) {
        lastInsertedText = nil
        proxyProvider?()?.deleteBackward()
        if withHaptic {
            triggerImpact(.light)
        }
    }

    func advanceToNextInputMode() {
        autoStartTask?.cancel()
        autoStartTask = nil
        advanceInputModeHandler?()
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

        let voiceIsolation = config.voiceIsolation

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.webCapture.startCapture(
                    voiceIsolation: voiceIsolation,
                    onLive: { [weak self] in
                        guard let self, self.sessionID == currentSession else { return }
                        guard case .connecting(let currentLocked) = self.state else { return }
                        self.state = .recording(startedAt: Date(), locked: currentLocked, level: 0)
                        // Crisp tactile "Go!" cue the instant CoreAudio begins delivering real frames.
                        self.triggerImpact(.rigid)
                    },
                    onLevel: { [weak self] peak in
                        guard let self, self.sessionID == currentSession else { return }
                        if case .recording(let started, let isLocked, let previousLevel) = self.state {
                            // Smooth level slightly for fluid visual rings and rolling waveform bars.
                            let smoothed = max(peak, previousLevel * 0.65)
                            self.state = .recording(startedAt: started, locked: isLocked, level: smoothed)
                            let barHeight = min(1.0, max(0.08, pow(peak, 0.65)))
                            self.recentAudioLevels.removeFirst()
                            self.recentAudioLevels.append(barHeight)
                        }
                    },
                    onError: { [weak self] message in
                        guard let self, self.sessionID == currentSession else { return }
                        self.isStartingCapture = false
                        self.pendingReleaseWhileStarting = false
                        self.activeRecordingStartedAt = nil
                        self.triggerNotification(.error)
                        self.showTransientError(message, duration: 4.0)
                    }
                )

                guard self.sessionID == currentSession else { return }
                self.isStartingCapture = false

                if self.pendingReleaseWhileStarting,
                   case .recording(_, let isLocked, _) = self.state,
                   !isLocked {
                    self.pendingReleaseWhileStarting = false
                    self.stopAndTranscribe()
                }
            } catch {
                guard self.sessionID == currentSession else { return }
                self.isStartingCapture = false
                self.pendingReleaseWhileStarting = false
                self.activeRecordingStartedAt = nil

                if let captureError = error as? KeyboardWebCapture.CaptureError,
                   case .cancelled = captureError {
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

        let activeConfig = settingsStore.loadConfig()
        config = activeConfig
        let keys = keychain.loadKeys()
        isAPIReady = keys.isReady(for: activeConfig)

        pipelineTask?.cancel()
        pipelineTask = Task { @MainActor [weak self] in
            guard let self else { return }

            guard let captureResult = await self.webCapture.stopCapture() else {
                guard self.sessionID == currentSession else { return }
                self.state = .idle
                return
            }

            guard self.sessionID == currentSession, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: captureResult.wavURL)
                return
            }

            guard captureResult.frames > 0, captureResult.durationSeconds >= 0.2 else {
                try? FileManager.default.removeItem(at: captureResult.wavURL)
                self.showTransientError("Hold a little longer to speak", duration: 2.2)
                return
            }

            self.retryableWavURL = captureResult.wavURL
            self.canRetryLastCapture = true
            self.runPipeline(
                wavURL: captureResult.wavURL,
                config: activeConfig,
                keys: keys,
                sessionID: currentSession
            )
        }
    }

    private func runPipeline(
        wavURL: URL,
        config activeConfig: DictationConfig,
        keys: APIKeys,
        sessionID currentSession: UInt64
    ) {
        pipelineTask?.cancel()
        pipelineTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                let result = try await self.pipeline.run(
                    wavURL: wavURL,
                    config: activeConfig,
                    keys: keys,
                    onStage: { [weak self] stage in
                        Task { @MainActor [weak self] in
                            guard let self, self.sessionID == currentSession else { return }
                            switch stage {
                            case .transcribing:
                                self.state = .transcribing
                            case .cleaningUp:
                                self.state = .cleaningUp
                            }
                        }
                    },
                    localTranscriber: { url, cfg in
                        try await KeyboardLocalSTTRunner.shared.transcribe(wavURL: url, config: cfg)
                    }
                )

                guard self.sessionID == currentSession, !Task.isCancelled else { return }

                // Audio succeeded — remove temp WAV file now.
                self.clearRetryableAudio()

                if activeConfig.saveHistory {
                    let historyItem = DictationHistoryItem(
                        id: UUID(),
                        createdAt: Date(),
                        rawTranscript: result.rawTranscript,
                        cleanedText: result.cleanedText,
                        provider: activeConfig.provider,
                        model: self.activeModelDisplay,
                        transcriptionMs: result.transcriptionMs,
                        cleanupMs: result.cleanupMs,
                        cachedInputTokens: result.cachedInputTokens
                    )
                    self.settingsStore.appendHistory(historyItem)
                }

                let cleaned = result.cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else {
                    self.showTransientError("No speech detected", duration: 2.5)
                    return
                }

                if self.isKeyboardVisible, self.proxyProvider?() != nil {
                    let inserted = self.insertFormattedText(cleaned)
                    self.lastInsertedText = inserted
                    self.triggerNotification(.success)
                    let previewText: String
                    if result.usedOfflineFallback {
                        if result.cleanupMs == 0 || result.cleanedText == result.rawTranscript {
                            previewText = "RAW FALLBACK · \(cleaned)"
                        } else {
                            previewText = "ON-DEVICE FALLBACK · \(cleaned)"
                        }
                    } else {
                        previewText = cleaned
                    }
                    self.showInsertedPreview(previewText)
                } else {
                    // Keyboard dismissed mid-flight: preserve cleaned text for one-tap recovery next time.
                    self.settingsStore.saveHeldDictation(cleaned)
                    self.heldDictation = self.settingsStore.loadHeldDictation()
                    self.state = .idle
                }
            } catch {
                guard self.sessionID == currentSession, !Task.isCancelled else { return }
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
        canRetryLastCapture = false
    }

    @discardableResult
    private func insertFormattedText(_ text: String) -> String? {
        guard let proxy = proxyProvider?() else { return nil }
        let formatted = Self.formattedInsertion(for: text, contextBeforeInput: proxy.documentContextBeforeInput)
        guard !formatted.isEmpty else { return nil }
        proxy.insertText(formatted)
        return formatted
    }

    private func showInsertedPreview(_ preview: String) {
        statusResetTask?.cancel()
        state = .inserted(preview: preview)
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
                self.state = .idle
            }
        }
    }

    private static func isRetryableError(_ error: Error) -> Bool {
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
            case .emptyAudio, .emptyTranscript, .missingCleanupKey:
                return false
            case .httpError(_, let code, _):
                return code != 401 && code != 403
            case .invalidResponse:
                return true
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
            case .missingCleanupKey(let provider):
                return "Add \(provider.displayName) API key in Clear Dictation"
            case .emptyAudio:
                return "No audio captured — try again"
            case .emptyTranscript:
                return "No speech detected"
            case .httpError(let stage, let statusCode, let message):
                if statusCode == 401 || statusCode == 403 {
                    return "Invalid API key (\(stage))"
                }
                if statusCode == 429 {
                    return "Rate limited (\(stage)) — retry shortly"
                }
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "\(stage) failed (HTTP \(statusCode))" : trimmed
            case .invalidResponse(let stage):
                return "Unexpected response from \(stage)"
            }
        }
        return error.localizedDescription
    }

    // MARK: - Haptics

    private func triggerImpact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard config.hapticsEnabled else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }

    private func triggerNotification(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard config.hapticsEnabled else { return }
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
    }
}
