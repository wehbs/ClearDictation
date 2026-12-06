import ClearDictationKit
import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class KeyboardViewModel {
    enum DictationState: Equatable {
        case idle
        case recording(startedAt: Date, locked: Bool, level: Float)
        case transcribing
        case cleaningUp
        case inserted(preview: String)
        case error(String)

        var isRecording: Bool {
            if case .recording = self { return true }
            return false
        }

        var isLockedRecording: Bool {
            if case .recording(_, let locked, _) = self { return locked }
            return false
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
        case missingAPIKeys(providerName: String)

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
                return "Enable Allow Full Access in Settings → Keyboards → ClearDictation for mic & network."
            case .missingAPIKeys(let providerName):
                return "Open ClearDictation to add your Groq and \(providerName) API keys."
            }
        }
    }

    private(set) var state: DictationState = .idle
    private(set) var config: DictationConfig
    private(set) var hasFullAccess: Bool = false
    private(set) var isAPIReady: Bool = false
    private(set) var heldDictation: HeldDictation?
    private(set) var needsInputModeSwitchKey: Bool = true
    private(set) var lastInsertedCharacterCount: Int = 0

    var canUndoLastDictation: Bool {
        lastInsertedCharacterCount > 0
    }

    var setupIssue: SetupIssue? {
        if !hasFullAccess {
            return .fullAccessRequired
        }
        if !isAPIReady {
            return .missingAPIKeys(providerName: config.provider.displayName)
        }
        return nil
    }

    var isReadyToDictate: Bool {
        setupIssue == nil
    }

    var providerBadgeText: String {
        "\(config.provider.displayName) · \(config.model)"
    }

    private let settingsStore: DictationSettingsStore
    private let keychain: SharedKeychain
    private let pipeline: DictationPipeline
    private let webCapture: KeyboardWebCapture

    private var proxyProvider: (() -> UITextDocumentProxy?)?
    private var advanceInputModeHandler: (() -> Void)?

    private var isKeyboardVisible = false
    private var sessionID: UInt64 = 0
    private var isStartingCapture = false
    private var pendingReleaseWhileStarting = false
    private var activeRecordingStartedAt: Date?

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
        advanceInputMode: @escaping () -> Void
    ) {
        self.proxyProvider = proxyProvider
        self.advanceInputModeHandler = advanceInputMode
    }

    func handleAppear(
        hostView: UIView,
        hasFullAccess: Bool,
        needsInputModeSwitchKey: Bool
    ) {
        isKeyboardVisible = true
        self.hasFullAccess = hasFullAccess
        self.needsInputModeSwitchKey = needsInputModeSwitchKey
        refreshEnvironment()
        webCapture.attach(to: hostView)
        webCapture.prewarmIfPermitted(hasFullAccess: hasFullAccess)
    }

    func handleInputModeSwitchKeyChanged(_ needsSwitchKey: Bool) {
        needsInputModeSwitchKey = needsSwitchKey
    }

    func handleDisappear() {
        isKeyboardVisible = false
        // If actively recording when keyboard dismisses, release the mic cleanly.
        // If already transcribing/cleaning up, let pipelineTask finish so it saves HeldDictation!
        if state.isRecording {
            cancelActiveRecording()
        }
    }

    func handleMemoryWarning() {
        if !state.isRecording {
            webCapture.teardown()
        }
    }

    func teardown() {
        isKeyboardVisible = false
        startTask?.cancel()
        startTask = nil
        statusResetTask?.cancel()
        statusResetTask = nil
        webCapture.teardown()
    }

    func refreshEnvironment() {
        let latestConfig = settingsStore.loadConfig()
        config = latestConfig
        let keys = keychain.loadKeys()
        isAPIReady = keys.isReady(for: latestConfig.provider)
        heldDictation = settingsStore.loadHeldDictation()
    }

    // MARK: - Dictation Controls

    func beginHoldToTalk() {
        refreshEnvironment()
        guard ensureReadyForDictation() else { return }

        switch state {
        case .idle, .inserted, .error:
            startRecording(locked: false)
        case .recording, .transcribing, .cleaningUp:
            break
        }
    }

    func endHoldToTalk() {
        guard case .recording(_, let locked, _) = state, !locked else { return }

        if isStartingCapture {
            let elapsed = activeRecordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            if elapsed < 0.25 {
                // Quick accidental tap on Hold-to-Talk: cancel gracefully instead of erroring.
                cancelActiveRecording()
                showTransientError("Hold to speak, or tap Hands-Free")
            } else {
                pendingReleaseWhileStarting = true
            }
            return
        }

        stopAndTranscribe()
    }

    func toggleHandsFreeLock() {
        switch state {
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
        statusResetTask?.cancel()
        statusResetTask = nil

        if state.isRecording {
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

    // MARK: - Held Dictation Recovery

    func insertHeldDictation() {
        guard let held = heldDictation else { return }
        let insertedCount = insertFormattedText(held.text)
        settingsStore.clearHeldDictation()
        heldDictation = nil

        guard insertedCount > 0 else { return }
        lastInsertedCharacterCount = insertedCount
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
        guard lastInsertedCharacterCount > 0, let proxy = proxyProvider?() else { return }
        let count = lastInsertedCharacterCount
        lastInsertedCharacterCount = 0
        for _ in 0..<count {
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
        lastInsertedCharacterCount = 0
        proxyProvider?()?.insertText(" ")
        triggerImpact(.light)
    }

    func insertReturn() {
        lastInsertedCharacterCount = 0
        proxyProvider?()?.insertText("\n")
        triggerImpact(.light)
    }

    func deleteBackward(withHaptic: Bool = true) {
        lastInsertedCharacterCount = 0
        proxyProvider?()?.deleteBackward()
        if withHaptic {
            triggerImpact(.light)
        }
    }

    func advanceToNextInputMode() {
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

        sessionID &+= 1
        let currentSession = sessionID
        let startedAt = Date()
        activeRecordingStartedAt = startedAt
        isStartingCapture = true
        pendingReleaseWhileStarting = false

        state = .recording(startedAt: startedAt, locked: locked, level: 0)
        triggerImpact(locked ? .medium : .light)

        let voiceIsolation = config.voiceIsolation

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.webCapture.startCapture(
                    voiceIsolation: voiceIsolation,
                    onLevel: { [weak self] peak in
                        guard let self, self.sessionID == currentSession else { return }
                        if case .recording(let started, let isLocked, let previousLevel) = self.state {
                            // Smooth level slightly for fluid visual rings.
                            let smoothed = max(peak, previousLevel * 0.65)
                            self.state = .recording(startedAt: started, locked: isLocked, level: smoothed)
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
        isAPIReady = keys.isReady(for: activeConfig.provider)

        pipelineTask?.cancel()
        pipelineTask = Task { @MainActor [weak self] in
            guard let self else { return }

            guard let captureResult = await self.webCapture.stopCapture() else {
                guard self.sessionID == currentSession else { return }
                self.state = .idle
                return
            }

            defer {
                try? FileManager.default.removeItem(at: captureResult.wavURL)
            }

            guard self.sessionID == currentSession, !Task.isCancelled else { return }

            guard captureResult.frames > 0, captureResult.durationSeconds >= 0.2 else {
                self.showTransientError("Hold a little longer to speak", duration: 2.2)
                return
            }

            do {
                let result = try await self.pipeline.run(
                    wavURL: captureResult.wavURL,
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
                    }
                )

                guard self.sessionID == currentSession, !Task.isCancelled else { return }

                let historyItem = DictationHistoryItem(
                    id: UUID(),
                    createdAt: Date(),
                    rawTranscript: result.rawTranscript,
                    cleanedText: result.cleanedText,
                    provider: activeConfig.provider,
                    model: activeConfig.model,
                    transcriptionMs: result.transcriptionMs,
                    cleanupMs: result.cleanupMs,
                    cachedInputTokens: result.cachedInputTokens
                )
                self.settingsStore.appendHistory(historyItem)

                let cleaned = result.cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else {
                    self.showTransientError("No speech detected", duration: 2.5)
                    return
                }

                if self.isKeyboardVisible, self.proxyProvider?() != nil {
                    let insertedCount = self.insertFormattedText(cleaned)
                    self.lastInsertedCharacterCount = insertedCount
                    self.triggerNotification(.success)
                    self.showInsertedPreview(cleaned)
                } else {
                    // Keyboard dismissed mid-flight: preserve cleaned text for one-tap recovery next time.
                    self.settingsStore.saveHeldDictation(cleaned)
                    self.heldDictation = self.settingsStore.loadHeldDictation()
                    self.state = .idle
                }
            } catch {
                guard self.sessionID == currentSession, !Task.isCancelled else { return }
                self.triggerNotification(.error)
                self.showTransientError(Self.userFriendlyError(error), duration: 4.5)
            }
        }
    }

    @discardableResult
    private func insertFormattedText(_ text: String) -> Int {
        guard let proxy = proxyProvider?() else { return 0 }
        let formatted = Self.formattedInsertion(for: text, contextBeforeInput: proxy.documentContextBeforeInput)
        guard !formatted.isEmpty else { return 0 }
        proxy.insertText(formatted)
        return formatted.count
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

    private static func userFriendlyError(_ error: Error) -> String {
        if let pipelineError = error as? DictationPipelineError {
            switch pipelineError {
            case .missingGroqKey:
                return "Add Groq API key in ClearDictation"
            case .missingCleanupKey(let provider):
                return "Add \(provider.displayName) API key in ClearDictation"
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
