import ClearDictationKit
import Foundation
import Observation
import os
import UIKit

extension UITextDocumentProxy {
    /// UIKit declares `documentIdentifier` non-optional, but it can return nil while the host's
    /// text field goes away. Reading the property then traps in the `UUID` bridge and kills the
    /// keyboard, so read it through the Objective-C runtime, where nil is allowed.
    var safeDocumentIdentifier: UUID? {
        perform(#selector(getter: UITextDocumentProxy.documentIdentifier))?.takeUnretainedValue() as? UUID
    }
}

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
        case setupIncomplete
        case modelsDownloading
        case modelSetupRequired

        var badgeText: String {
            switch self {
            case .fullAccessRequired:
                return "Allow Full Access"
            case .setupIncomplete:
                return "Finish Setup"
            case .modelsDownloading:
                return "Downloading Models…"
            case .modelSetupRequired:
                return "Download Models"
            }
        }

        var guidanceText: String {
            switch self {
            case .fullAccessRequired:
                return "Settings → Apps → Clear Dictation → Keyboards → Allow Full Access"
            case .setupIncomplete:
                return "Open Clear Dictation to choose your setup."
            case .modelsDownloading:
                return "Open Clear Dictation to check download progress."
            case .modelSetupRequired:
                return "Open Clear Dictation to finish downloading models."
            }
        }

        var systemImage: String {
            switch self {
            case .fullAccessRequired, .modelSetupRequired:
                return "exclamationmark.triangle"
            case .setupIncomplete:
                return "gearshape"
            case .modelsDownloading:
                return "arrow.down.circle"
            }
        }

        var isWarningIcon: Bool {
            switch self {
            case .fullAccessRequired, .modelSetupRequired:
                return true
            case .setupIncomplete, .modelsDownloading:
                return false
            }
        }
    }

    struct ModelWarmupPresentation: Equatable {
        enum Stage: Equatable {
            case speech
            case cleanup
        }

        enum DialStatus: Equatable {
            case waiting
            case active
            case done
        }

        let activeStage: Stage
        let includesBothStages: Bool
        let speechCompletedInSequence: Bool
        let isCompleted: Bool
        let activeStartedAt: Date

        init(
            activeStage: Stage,
            includesBothStages: Bool,
            speechCompletedInSequence: Bool,
            isCompleted: Bool = false,
            activeStartedAt: Date
        ) {
            self.activeStage = activeStage
            self.includesBothStages = includesBothStages
            self.speechCompletedInSequence = speechCompletedInSequence
            self.isCompleted = isCompleted
            self.activeStartedAt = activeStartedAt
        }

        var speechDialStatus: DialStatus {
            if isCompleted || speechCompletedInSequence {
                return .done
            }
            return activeStage == .speech ? .active : .waiting
        }

        var cleanupDialStatus: DialStatus {
            if isCompleted {
                return .done
            }
            return activeStage == .cleanup ? .active : .waiting
        }

        var connectorFilled: Bool {
            includesBothStages && (speechCompletedInSequence || isCompleted)
        }

        var topBarText: String {
            guard includesBothStages else { return "Setup" }
            return (activeStage == .speech && !isCompleted)
                ? "Setup · 1 of 2"
                : "Setup · 2 of 2"
        }
    }

    private static let quickTapLockThreshold: TimeInterval = 0.35
    private static let emptyWaveform = [Float](repeating: 0, count: 24)
    private static let staleTempAudioAge: TimeInterval = 300

    private(set) var state: DictationState = .idle {
        didSet {
            if oldValue.isConnecting && !state.isConnecting {
                cancelWarmStartGrace()
            }
        }
    }
    private(set) var config: DictationConfig
    private(set) var hasFullAccess: Bool = false
    private(set) var heldDictation: HeldDictation?
    private(set) var needsInputModeSwitchKey: Bool = true
    private(set) var isLandscape: Bool = false
    private(set) var keyboardAppearance: UIKeyboardAppearance = .default
    private(set) var isPadIdiom: Bool = UIDevice.current.userInterfaceIdiom == .pad
    private(set) var lastInsertedText: String?
    private(set) var isTrackpadActive: Bool = false
    private(set) var isMicReadyHot: Bool = false
    // The task's lifetime controls presentation only. Capture stays connecting until onLive.
    private var warmStartGraceTask: Task<Void, Never>?
    var isInWarmStartGrace: Bool { warmStartGraceTask != nil }
    var showsListeningWaveform: Bool { state.isRecording || isInWarmStartGrace }
    private(set) var recentAudioLevels = emptyWaveform
    private(set) var canRetryLastCapture: Bool = false
    private(set) var hasStreamedPartialText: Bool = false
    private(set) var speechModelWarmupStartedAt: Date?
    private(set) var isSpeechModelColdCompiling: Bool = false
    private(set) var isSlowWarmupDetected: Bool = false
    private(set) var isPendingColdWarmup: Bool = false
    private(set) var localCleanupWarmupStartedAt: Date?
    private(set) var isLocalCleanupColdCompiling: Bool = false
    private(set) var isLoadingLocalCleanupModel: Bool = false
    private(set) var isLocalCleanupLoadingColdCompile: Bool = false
    private(set) var expectsLocalCleanupAfterSpeechWarmup: Bool = false
    private(set) var didCompleteSpeechWarmupInCurrentSequence: Bool = false
    private(set) var warmupSequencePhase: KeyboardWarmupSequenceCoordinator.Phase = .idle
    private(set) var suppressSlowWarmupHintAfterSequence: Bool = false
    private(set) var transientStatusNotice: String? = nil

    /// True while the process-scoped one-time warmup sequence (1-stage or 2-stage Twin Dials,
    /// including the brief completion checkmark beat) is actively holding the primary stage.
    var isBlockingForWarmupSequence: Bool {
        guard setupIssue == nil, !state.isActiveCapture, !state.isProcessing else {
            return false
        }
        switch warmupSequencePhase {
        case .idle:
            return false
        case .speech:
            return config.transcriptionEngine == .cohereNano
        case .cleanup:
            return config.needsLocalCleanupModel
        case .completed(_, let finalStage, _):
            switch finalStage {
            case .speech:
                return config.transcriptionEngine == .cohereNano
            case .cleanup:
                return config.needsLocalCleanupModel
            }
        }
    }

    /// True while the keyboard should hold recording and show the one-time speech-model
    /// optimization state (cold E5RT compile after install/update/cache purge, or an unexpectedly
    /// slow warm load while idle). Routine ~1 s warm reloads never block recording.
    var isBlockingForSpeechModelWarmup: Bool {
        guard setupIssue == nil,
              config.transcriptionEngine == .cohereNano else {
            return false
        }
        guard !state.isActiveCapture, !state.isProcessing else {
            return false
        }
        return isSpeechModelColdCompiling || isPendingColdWarmup || isSlowWarmupDetected
    }

    /// True while the keyboard is performing the one-time Clear Local Neural Engine
    /// optimization after install, app update, or iOS update.
    var isBlockingForLocalCleanupWarmup: Bool {
        guard setupIssue == nil,
              config.needsLocalCleanupModel else {
            return false
        }
        guard !state.isActiveCapture, !state.isProcessing else {
            return false
        }
        return isLocalCleanupColdCompiling
    }

    var isBlockingForModelWarmup: Bool {
        isBlockingForWarmupSequence || isBlockingForSpeechModelWarmup || isBlockingForLocalCleanupWarmup
    }

    var activeModelWarmupPresentation: ModelWarmupPresentation? {
        if isBlockingForWarmupSequence {
            switch warmupSequencePhase {
            case .idle:
                break
            case .speech(let startedAt, let includesCleanup):
                return ModelWarmupPresentation(
                    activeStage: .speech,
                    includesBothStages: includesCleanup,
                    speechCompletedInSequence: false,
                    isCompleted: false,
                    activeStartedAt: startedAt
                )
            case .cleanup(let startedAt, let followedSpeech):
                return ModelWarmupPresentation(
                    activeStage: .cleanup,
                    includesBothStages: followedSpeech,
                    speechCompletedInSequence: followedSpeech,
                    isCompleted: false,
                    activeStartedAt: startedAt
                )
            case .completed(let includesBoth, let finalStage, let completedAt):
                return ModelWarmupPresentation(
                    activeStage: finalStage == .speech ? .speech : .cleanup,
                    includesBothStages: includesBoth,
                    speechCompletedInSequence: includesBoth || finalStage == .speech,
                    isCompleted: true,
                    activeStartedAt: completedAt
                )
            }
        }
        if isBlockingForSpeechModelWarmup {
            let includesBoth = expectsLocalCleanupAfterSpeechWarmup || willPerformColdLocalCleanupWarmup()
            return ModelWarmupPresentation(
                activeStage: .speech,
                includesBothStages: includesBoth,
                speechCompletedInSequence: false,
                isCompleted: false,
                activeStartedAt: speechModelWarmupStartedAt ?? Date()
            )
        }
        if isBlockingForLocalCleanupWarmup {
            let followedSpeech = didCompleteSpeechWarmupInCurrentSequence
            return ModelWarmupPresentation(
                activeStage: .cleanup,
                includesBothStages: followedSpeech,
                speechCompletedInSequence: followedSpeech,
                isCompleted: false,
                activeStartedAt: localCleanupWarmupStartedAt ?? Date()
            )
        }
        return nil
    }

    var showIdleWarmupHint: Bool {
        isBlockingForModelWarmup
    }

    var canUndoLastDictation: Bool {
        guard let lastInsertedText, !lastInsertedText.isEmpty else { return false }
        return true
    }

    var setupIssue: SetupIssue? {
        if !hasFullAccess {
            return .fullAccessRequired
        }
        if !hasConfirmedSetupChoice {
            return .setupIncomplete
        }
        let missingSpeech = config.transcriptionEngine == .cohereNano
            && shouldCheckLocalSpeechModelInstalled
            && !isCohereModelInstalled
        let missingCleanup = config.needsLocalCleanupModel
            && shouldCheckLocalCleanupModelInstalled
            && !isLocalCleanupModelInstalled
        if missingSpeech || missingCleanup {
            return isModelDownloadActive ? .modelsDownloading : .modelSetupRequired
        }
        return nil
    }

    private static func usedOnDeviceFallback(
        for config: DictationConfig,
        result: DictationResult
    ) -> Bool {
        guard result.usedOfflineFallback,
              config.provider.supportsOfflineFallback else {
            return false
        }
        return result.cleanupOutcome == .onDeviceFallback
    }

    private static func modelLabel(for config: DictationConfig, result: DictationResult) -> String {
        if result.usedOfflineFallback {
            guard usedOnDeviceFallback(for: config, result: result) else {
                return "Raw (On-Device)"
            }
            switch result.fallbackProvider {
            case .localCleanup:
                return "Clear Cleanup (Fallback)"
            case .appleIntelligence:
                return "Apple On-Device (Fallback)"
            default:
                return "Apple On-Device (Fallback)"
            }
        }
        switch config.provider {
        case .applePrivateCloud:
            return "Apple Private Cloud"
        case .localCleanup:
            return result.cleanupOutcome == .off
                ? "Clear Cleanup (Spanish Pass-Through)"
                : "Clear Cleanup (LFM3-1.7B)"
        case .appleIntelligence:
            return "Apple On-Device"
        case .chatGPT:
            return "ChatGPT (gpt-6.2-sol)"
        case .openAIFast:
            return "OpenAI Fast (gpt-6.2-sol)"
        case .off:
            return "Off (Speech Only)"
        }
    }

    var activeLanguage: DictationLanguage {
        config.resolvedLanguage
    }

    var availableLanguages: [DictationLanguage] {
        config.availableLanguages
    }

    var effectiveCleanupState: EffectiveCleanupState {
        config.effectiveCleanupState
    }

    var isCleanupEnabled: Bool {
        config.isCleanupEnabled
    }

    var isEffectiveCleanupActive: Bool {
        config.isEffectiveCleanupActive
    }

    var isCleanupBypassedForLanguage: Bool {
        config.isCleanupBypassedForLanguage
    }

    var requiresEnglishSwitchToEnableStyle: Bool {
        config.requiresEnglishSwitchToEnableStyle
    }

    func clearTransientStatusNotice() {
        statusNoticeTask?.cancel()
        statusNoticeTask = nil
        transientStatusNotice = nil
    }

    private func showTransientStatusNotice(_ message: String, duration: TimeInterval = 1.8) {
        statusNoticeTask?.cancel()
        transientStatusNotice = message
        statusNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            if self.transientStatusNotice == message {
                self.transientStatusNotice = nil
            }
            self.statusNoticeTask = nil
        }
    }

    func cancelPendingAutoStart() {
        cancelAutoStart()
    }

    private func providerReady(_ provider: CleanupProvider, localCleanupInstalled: Bool? = nil) -> Bool {
        let message: String
        if !hardwareProfile.isCleanupProviderSupported(provider) {
            message = "Choose a cloud cleanup provider in Clear Dictation Settings"
        } else if provider == .localCleanup && config.needsLocalCleanupModel && shouldCheckLocalCleanupModelInstalled
                    && !(localCleanupInstalled ?? localCleanupModelInstalledChecker()) {
            message = "Download Clear Cleanup in Clear Dictation"
        } else if provider == .chatGPT, openAICleaner == nil, let issue = ChatGPTSessionStore.shared.status.issue {
            message = issue.message
        } else if provider.requiresOpenAIAPIKey && shouldCheckOpenAIKey && !openAIKeyChecker() {
            message = "Add your OpenAI key in Clear Dictation"
        } else {
            return true
        }
        triggerNotification(.warning)
        showTransientError(message, duration: 4.0)
        return false
    }

    func setCleanupEnabled(_ enabled: Bool) {
        cancelAutoStart()
        guard setupIssue == nil, !state.isActiveCapture, !state.isProcessing, !isBlockingForModelWarmup else { return }
        var updated = settingsStore.loadConfig()
        let priorProvider = updated.provider

        if enabled {
            guard providerReady(updated.resolvedActiveProvider) else { return }
        }

        updated.setCleanupEnabled(enabled)
        guard updated.provider != config.provider
                || updated.lastActiveProvider != config.lastActiveProvider
                || updated.language != config.language
                || updated.rememberedAutoLanguage != config.rememberedAutoLanguage
                || updated.provider != priorProvider else {
            return
        }
        clearTransientStatusNotice()
        let hadPCC = config.provider == .applePrivateCloud || priorProvider == .applePrivateCloud
        settingsStore.saveConfig(updated)
        config = updated
        if hadPCC || updated.provider == .applePrivateCloud {
            privateCloudCacheClearer()
        }
        if updated.needsLocalCleanupModel {
            prewarmLocalCleanupIfNeeded()
        }
        syncSharedWarmupInProgress()

        triggerImpact(.light)
        let announcement: String
        switch updated.effectiveCleanupState {
        case .active(let provider):
            announcement = "Cleanup on, \(provider.displayName), \(updated.style.displayName)"
        case .bypassedForLanguage:
            announcement = "Spanish, speech only. Clear Cleanup supports English only."
        case .off:
            announcement = "Cleanup off"
        }
        UIAccessibility.post(notification: .announcement, argument: announcement)
    }

    func selectStyle(_ style: DictationStyle) {
        cancelAutoStart()
        guard setupIssue == nil, !state.isActiveCapture, !state.isProcessing, !isBlockingForModelWarmup else { return }
        var updated = settingsStore.loadConfig()
        let wasOff = !updated.isCleanupEnabled
        let priorEnabled = config.isCleanupEnabled
        guard wasOff || !priorEnabled || config.style != style || updated.style != style else { return }

        if wasOff {
            guard providerReady(updated.resolvedActiveProvider) else { return }
            updated.setCleanupEnabled(true)
        }

        clearTransientStatusNotice()
        updated.style = style
        settingsStore.saveConfig(updated)
        config = updated
        privateCloudCacheClearer()
        if wasOff && updated.needsLocalCleanupModel {
            prewarmLocalCleanupIfNeeded()
        }
        syncSharedWarmupInProgress()
        triggerImpact(.light)
        if wasOff || !priorEnabled {
            UIAccessibility.post(
                notification: .announcement,
                argument: updated.isCleanupBypassedForLanguage
                    ? "Spanish, speech only. Clear Cleanup supports English only."
                    : "Cleanup on, \(updated.provider.displayName), \(style.displayName)"
            )
        }
    }

    func switchToEnglishAndResumeCleanup() {
        cancelAutoStart()
        guard setupIssue == nil, !state.isActiveCapture, !state.isProcessing else { return }
        var updated = settingsStore.loadConfig()
        updated.applyLanguageSelection(.english)
        clearTransientStatusNotice()
        settingsStore.saveConfig(updated)
        config = updated
        if updated.needsLocalCleanupModel {
            prewarmLocalCleanupIfNeeded()
        }
        syncSharedWarmupInProgress()
        triggerImpact(.light)
        UIAccessibility.post(
            notification: .announcement,
            argument: "English, \(updated.style.displayName) cleanup."
        )
    }

    func switchToEnglishAndSelectStyle(_ style: DictationStyle) {
        cancelAutoStart()
        guard setupIssue == nil, !state.isActiveCapture, !state.isProcessing, !isBlockingForModelWarmup else { return }
        var updated = settingsStore.loadConfig()
        if !updated.isCleanupEnabled {
            guard providerReady(updated.resolvedActiveProvider) else { return }
        }
        clearTransientStatusNotice()
        updated.switchToEnglishAndEnableStyle(style)
        settingsStore.saveConfig(updated)
        config = updated
        privateCloudCacheClearer()
        if updated.needsLocalCleanupModel {
            prewarmLocalCleanupIfNeeded()
        }
        syncSharedWarmupInProgress()
        triggerImpact(.light)
        UIAccessibility.post(
            notification: .announcement,
            argument: "English, \(style.displayName) cleanup."
        )
    }

    func selectLanguage(_ language: DictationLanguage) {
        cancelAutoStart()
        guard setupIssue == nil, !state.isActiveCapture, !state.isProcessing else { return }
        var updated = settingsStore.loadConfig()
        let wasBypassed = config.isCleanupBypassedForLanguage
        let previousResolved = activeLanguage
        let previousRaw = config.language
        let previousRememberedAuto = config.rememberedAutoLanguage
        updated.applyLanguageSelection(language)
        guard updated.resolvedLanguage != previousResolved
                || updated.language != previousRaw
                || updated.rememberedAutoLanguage != previousRememberedAuto else {
            return
        }
        settingsStore.saveConfig(updated)
        config = updated
        guard updated.resolvedLanguage != previousResolved else { return }
        triggerImpact(.light)

        if updated.isCleanupBypassedForLanguage {
            syncSharedWarmupInProgress()
            showTransientStatusNotice("Spanish · Speech only", duration: 1.8)
            UIAccessibility.post(
                notification: .announcement,
                argument: "Spanish, speech only. Clear Cleanup supports English only."
            )
        } else {
            clearTransientStatusNotice()
            if wasBypassed && updated.needsLocalCleanupModel {
                prewarmLocalCleanupIfNeeded()
                syncSharedWarmupInProgress()
                UIAccessibility.post(
                    notification: .announcement,
                    argument: "English, \(updated.style.displayName) cleanup."
                )
            }
        }
    }

    private let settingsStore: DictationSettingsStore
    let hardwareProfile: DeviceHardwareProfile
    private let pipeline: DictationPipeline
    private let webCapture: any KeyboardAudioCapturing
    private let localTranscriber: (@Sendable (URL, DictationConfig) async throws -> String)?
    private let localTranscriberWithEngine: (@Sendable (URL, DictationConfig) async throws -> LocalTranscriptionOutput)?
    private let usesDefaultLocalSTTRunner: Bool
    private let localCleaner: (@Sendable (String, DictationConfig) async throws -> String)?
    private let localCleanupCleaner: DictationPipeline.LocalCleanupCleaner?
    private let privateCloudCleaner: (@Sendable (String, DictationConfig) async throws -> String)?
    private let openAICleaner: DictationPipeline.OpenAICleaner?
    private let privateCloudPrewarmer: @Sendable (DictationConfig) -> Void
    private let privateCloudCacheClearer: @Sendable () -> Void
    private let openAIKeyChecker: @Sendable () -> Bool
    private let shouldCheckOpenAIKey: Bool
    private let cohereModelInstalledChecker: @Sendable () -> Bool
    private let shouldCheckLocalSpeechModelInstalled: Bool
    private let localCleanupModelInstalledChecker: @Sendable () -> Bool
    private let shouldCheckLocalCleanupModelInstalled: Bool
    private let localSTTWarmupHandler: (@MainActor (TranscriptionEngine) -> Void)?
    private let localCleanupWarmPrewarmer: (@MainActor () -> Void)?
    private let autoStartDelay: Duration

    private(set) var hasConfirmedSetupChoice = true
    private(set) var isModelDownloadActive = false
    private(set) var isCohereModelInstalled = true
    private(set) var isLocalCleanupModelInstalled = true

    @ObservationIgnored private var proxyProvider: (() -> UITextDocumentProxy?)?
    @ObservationIgnored private var advanceInputModeHandler: (() -> Void)?
    @ObservationIgnored private var handleInputModeListHandler: ((UIView, UIEvent) -> Void)?
    @ObservationIgnored private weak var attachedHostView: UIView?

    @ObservationIgnored private var isKeyboardVisible = false
    @ObservationIgnored private var hasAutoStartedThisAppearance = false
    @ObservationIgnored private var didSweepOrphanedAudio = false
    @ObservationIgnored private var sessionID: UInt64 = 0
    @ObservationIgnored private var isStartingCapture = false
    @ObservationIgnored private var startedFromStandby = false
    @ObservationIgnored private var pendingReleaseWhileStarting = false
    @ObservationIgnored private var activeRecordingStartedAt: Date?
    @ObservationIgnored private var retryableWavURL: URL?
    @ObservationIgnored private var retryableDocumentID: UUID?
    @ObservationIgnored private var lastInsertedDocumentID: UUID?

    private var visibleProxy: UITextDocumentProxy? {
        guard isKeyboardVisible, ownerToken == sharedCacheOwnership.activeOwnerToken else { return nil }
        return proxyProvider?()
    }

    @MainActor
    final class StreamingInsertionSession {
        let documentIdentifier: UUID?

        init(documentIdentifier: UUID?) {
            self.documentIdentifier = documentIdentifier
        }

        // Loss of the original document is permanent for this recording, even if the same
        // proxy object later points back at it. Never use a matching text suffix as identity.
        func verifiedProxy(_ proxy: UITextDocumentProxy?) -> UITextDocumentProxy? {
            guard !isFinished, !isDetached else { return nil }
            guard let proxy, proxy.safeDocumentIdentifier == documentIdentifier else {
                detachWithoutRollback()
                return nil
            }
            return proxy
        }

        private(set) var isFinished = false
        private(set) var isDetached = false
        private(set) var acceptsPartials = true
        private(set) var hasInserted = false
        private(set) var emittedCleanText = ""
        private(set) var insertedTotal = ""
        private(set) var emittedInsertedSnapshots: [String] = []
        private(set) var didFailDivergentReconciliation = false

        func applyPartial(_ partial: String, to proxy: UITextDocumentProxy?) {
            // Track only what gets typed: `formattedInsertion` trims, so a remembered trailing space
            // would be missing from the field ("send it to18 Juniper Lane").
            let partial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
            guard acceptsPartials, !partial.isEmpty, let proxy = verifiedProxy(proxy) else { return }
            // Never stream live partials into password/secure fields where context cannot be verified.
            if proxy.isSecureTextEntry == true { return }
            if !hasInserted {
                let formatted = KeyboardViewModel.formattedInsertion(
                    for: partial,
                    contextBeforeInput: proxy.documentContextBeforeInput
                )
                guard !formatted.isEmpty, verifiedProxy(proxy) != nil else { return }
                // Mutate session state before calling `proxy.insertText` so synchronous `textDidChange`
                // callbacks see the updated tail instead of falsely detaching the stream.
                hasInserted = true
                emittedCleanText = partial
                insertedTotal = formatted
                recordSnapshot(formatted)
                proxy.insertText(formatted)
                return
            }
            guard partial.count > emittedCleanText.count,
                  partial.hasPrefix(emittedCleanText) else {
                return
            }
            let delta = String(partial.dropFirst(emittedCleanText.count))
            guard !delta.isEmpty else { return }
            emittedCleanText = partial
            insertedTotal += delta
            recordSnapshot(insertedTotal)
            proxy.insertText(delta)
        }

        /// Returns `true` when `before` matches the current streamed tail or a recent earlier
        /// chunk snapshot (protecting against lagged async iOS XPC `textDidChange` echoes).
        func matchesActiveStreamContext(before: String) -> Bool {
            if KeyboardViewModel.contextMatchesInsertedTail(before: before, inserted: insertedTotal) {
                return true
            }
            for snapshot in emittedInsertedSnapshots.reversed() where snapshot != insertedTotal {
                if KeyboardViewModel.contextMatchesInsertedTail(before: before, inserted: snapshot) {
                    return true
                }
            }
            return false
        }

        /// Stops accepting further live partials and rolls back any already-streamed prefix before
        /// entering an offline/on-device fallback, keeping the session ready to insert the final text.
        func resetForFallback(on proxy: UITextDocumentProxy?) {
            acceptsPartials = false
            guard let proxy = verifiedProxy(proxy), hasInserted else { return }
            if !rollbackUnlocked(on: proxy) { detachWithoutRollback() }
        }

        /// Attempts to roll back live partials when the keyboard dismisses mid-stream so completion
        /// can save the full result to `HeldDictation` without duplicating partial text in the field.
        @discardableResult
        func rollbackOnDisappear(on proxy: UITextDocumentProxy?) -> Bool {
            let original = verifiedProxy(proxy)
            detachWithoutRollback()
            guard hasInserted else { return true }
            guard let original else { return false }
            return rollbackUnlocked(on: original)
        }

        /// Marks the session detached (e.g. external cursor/text edit mid-stream) without deleting user edits.
        func detachWithoutRollback() {
            acceptsPartials = false
            isDetached = true
        }

        private func recordSnapshot(_ total: String) {
            if emittedInsertedSnapshots.last != total {
                emittedInsertedSnapshots.append(total)
                if emittedInsertedSnapshots.count > 64 {
                    emittedInsertedSnapshots.removeFirst(emittedInsertedSnapshots.count - 64)
                }
            }
        }

        @discardableResult
        func finalize(with finalCleaned: String, on proxy: UITextDocumentProxy) -> String? {
            guard let proxy = verifiedProxy(proxy) else {
                didFailDivergentReconciliation = true
                return nil
            }
            isFinished = true
            didFailDivergentReconciliation = false
            let trimmed = finalCleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                _ = rollbackUnlocked(on: proxy)
                return nil
            }
            if !hasInserted {
                let formatted = KeyboardViewModel.formattedInsertion(
                    for: trimmed,
                    contextBeforeInput: proxy.documentContextBeforeInput
                )
                guard !formatted.isEmpty, proxy.safeDocumentIdentifier == documentIdentifier else {
                    didFailDivergentReconciliation = true
                    return nil
                }
                proxy.insertText(formatted)
                hasInserted = true
                emittedCleanText = trimmed
                insertedTotal = formatted
                return formatted
            }
            if trimmed == emittedCleanText {
                return insertedTotal
            }
            if trimmed.hasPrefix(emittedCleanText) {
                let delta = String(trimmed.dropFirst(emittedCleanText.count))
                if !delta.isEmpty {
                    proxy.insertText(delta)
                    emittedCleanText = trimmed
                    insertedTotal += delta
                }
                return insertedTotal
            }
            // Rare divergence (e.g., normalization or mid-stream fallback): reconcile minimally.
            let commonCount = zip(emittedCleanText, trimmed).prefix(while: { $0 == $1 }).count
            let deleteCount = emittedCleanText.count - commonCount
            if deleteCount > 0,
               let before = proxy.documentContextBeforeInput,
               KeyboardViewModel.contextMatchesInsertedTail(before: before, inserted: insertedTotal) {
                for _ in 0..<deleteCount {
                    guard proxy.safeDocumentIdentifier == documentIdentifier else {
                        didFailDivergentReconciliation = true
                        return nil
                    }
                    proxy.deleteBackward()
                }
                guard proxy.safeDocumentIdentifier == documentIdentifier else {
                    didFailDivergentReconciliation = true
                    return nil
                }
                let leadingPrefixCount = insertedTotal.count - emittedCleanText.count
                let leadingPrefix = leadingPrefixCount > 0 ? String(insertedTotal.prefix(leadingPrefixCount)) : ""
                let suffixToInsert = String(trimmed.dropFirst(commonCount))
                if !suffixToInsert.isEmpty {
                    proxy.insertText(suffixToInsert)
                }
                emittedCleanText = trimmed
                insertedTotal = leadingPrefix + trimmed
                return insertedTotal
            }
            // Could not safely verify/delete the diverged partial in the host field.
            didFailDivergentReconciliation = true
            return insertedTotal
        }

        func rollback(on proxy: UITextDocumentProxy?) {
            let original = verifiedProxy(proxy)
            isFinished = true
            if let original { _ = rollbackUnlocked(on: original) }
        }

        @discardableResult
        private func rollbackUnlocked(on proxy: UITextDocumentProxy) -> Bool {
            guard hasInserted, !insertedTotal.isEmpty else { return true }
            let target = insertedTotal
            guard let before = proxy.documentContextBeforeInput,
                  KeyboardViewModel.contextMatchesInsertedTail(before: before, inserted: target) else {
                return false
            }
            // Clear tracking before calling `deleteBackward()` so synchronous `textDidChange`
            // callbacks do not see a partially deleted tail and falsely mark the session detached.
            hasInserted = false
            emittedCleanText = ""
            insertedTotal = ""
            emittedInsertedSnapshots.removeAll()
            for _ in 0..<target.count {
                guard proxy.safeDocumentIdentifier == documentIdentifier else { return false }
                proxy.deleteBackward()
            }
            return true
        }
    }

    @MainActor
    final class SharedCacheOwnership {
        static let shared = SharedCacheOwnership(coordinator: .shared)
        private let coordinator: OnDeviceModelCoordinator?
        private var nextToken: UInt64 = 0
        var activeOwnerToken: UInt64 = 0 {
            didSet {
                if let coordinator {
                    coordinator.activateOwnerEpoch(activeOwnerToken)
                    if coordinator === OnDeviceModelCoordinator.shared {
                        DictationPipeline.cancelScheduledBatchEviction()
                    }
                }
            }
        }

        init(coordinator: OnDeviceModelCoordinator? = nil) {
            self.coordinator = coordinator
        }

        func claimNextToken() -> UInt64 {
            if let coordinator {
                let epoch = coordinator.claimNextOwnerEpoch()
                nextToken = epoch
                activeOwnerToken = epoch
                return epoch
            }
            nextToken &+= 1
            activeOwnerToken = nextToken
            return nextToken
        }

        func scheduleBatchEvictionIfCoordinated(for token: UInt64) {
            guard let coordinator, coordinator === OnDeviceModelCoordinator.shared else { return }
            DictationPipeline.scheduleOwnerGuardedBatchEviction(
                expectedOwnerEpoch: token,
                coordinator: coordinator
            )
        }
    }

    @ObservationIgnored private let sharedCacheOwnership: SharedCacheOwnership
    @ObservationIgnored private let ownerToken: UInt64
    @ObservationIgnored private var activeStreamingSession: StreamingInsertionSession?
    @ObservationIgnored private var autoStartTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var pipelineTask: Task<Void, Never>?
    @ObservationIgnored private var statusResetTask: Task<Void, Never>?
    @ObservationIgnored private var statusNoticeTask: Task<Void, Never>?
    @ObservationIgnored private var retryableAudioExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var idleWarmupHintTask: Task<Void, Never>?
    @ObservationIgnored private var warmLocalCleanupPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private let warmLocalCleanupDismissed = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private var speechLoadObserverID: UUID?
    @ObservationIgnored private var localCleanupWarmupObserverID: UUID?
    @ObservationIgnored private var warmupSequenceObserverID: UUID?
    @ObservationIgnored private var micStandbyTimerTask: Task<Void, Never>?
    @ObservationIgnored private let micStandbyTimeoutProvider: @Sendable (KeepMicReadyDuration) -> Duration?
    @ObservationIgnored private let retryableAudioTTL: Duration
    @ObservationIgnored private let idleWarmupHintDelay: Duration

    private let impactHandler: (@MainActor (UIImpactFeedbackGenerator.FeedbackStyle) -> Void)?
    @ObservationIgnored private var impactGenerators: [UIImpactFeedbackGenerator.FeedbackStyle: UIImpactFeedbackGenerator] = [:]
    @ObservationIgnored private lazy var selectionGenerator = UISelectionFeedbackGenerator()
    @ObservationIgnored private var lastTrackpadSelectionHapticAt: ContinuousClock.Instant?
    @ObservationIgnored private lazy var notificationGenerator = UINotificationFeedbackGenerator()

    init(
        settingsStore: DictationSettingsStore = .shared,
        hardwareProfile: DeviceHardwareProfile = .currentHardwareOnly(),
        pipeline: DictationPipeline = DictationPipeline(),
        webCapture: any KeyboardAudioCapturing = KeyboardWebCapture.shared,
        localTranscriber: (@Sendable (URL, DictationConfig) async throws -> String)? = nil,
        localTranscriberWithEngine: (@Sendable (URL, DictationConfig) async throws -> LocalTranscriptionOutput)? = nil,
        localCleaner: (@Sendable (String, DictationConfig) async throws -> String)? = nil,
        localCleanupCleaner: DictationPipeline.LocalCleanupCleaner? = nil,
        privateCloudCleaner: (@Sendable (String, DictationConfig) async throws -> String)? = nil,
        openAICleaner: DictationPipeline.OpenAICleaner? = nil,
        privateCloudPrewarmer: @escaping @Sendable (DictationConfig) -> Void = { config in
            Task.detached(priority: .userInitiated) {
                ApplePrivateCloudCleaner.prewarm(config: config)
            }
        },
        privateCloudCacheClearer: @escaping @Sendable () -> Void = {
            ApplePrivateCloudCleaner.clearPrewarmedSession()
        },
        openAIKeyChecker: (@Sendable () -> Bool)? = nil,
        cohereModelInstalledChecker: (@Sendable () -> Bool)? = nil,
        localCleanupModelInstalledChecker: (@Sendable () -> Bool)? = nil,
        localSTTWarmupHandler: (@MainActor (TranscriptionEngine) -> Void)? = nil,
        localCleanupWarmPrewarmer: (@MainActor () -> Void)? = nil,
        autoStartDelay: Duration = .zero,
        retryableAudioTTL: Duration = .seconds(30),
        idleWarmupHintDelay: Duration = .milliseconds(3500),
        micStandbyTimeoutProvider: (@Sendable (KeepMicReadyDuration) -> Duration?)? = nil,
        impactHandler: (@MainActor (UIImpactFeedbackGenerator.FeedbackStyle) -> Void)? = nil,
        sharedCacheOwnership: SharedCacheOwnership? = nil
    ) {
        self.settingsStore = settingsStore
        self.hardwareProfile = hardwareProfile
        self.pipeline = pipeline
        self.webCapture = webCapture
        self.impactHandler = impactHandler
        self.localTranscriber = localTranscriber
        self.retryableAudioTTL = retryableAudioTTL
        self.idleWarmupHintDelay = idleWarmupHintDelay
        self.micStandbyTimeoutProvider = micStandbyTimeoutProvider ?? { duration in
            duration.idleTimeoutSeconds.map { .seconds($0) }
        }
        let usesDefaultSTT: Bool
        if let localTranscriberWithEngine {
            self.localTranscriberWithEngine = localTranscriberWithEngine
            usesDefaultSTT = false
        } else if localTranscriber == nil {
            self.localTranscriberWithEngine = { url, cfg in
                try await KeyboardLocalSTTRunner.shared.transcribeWithEngine(wavURL: url, config: cfg)
            }
            usesDefaultSTT = true
        } else {
            self.localTranscriberWithEngine = nil
            usesDefaultSTT = false
        }
        self.usesDefaultLocalSTTRunner = usesDefaultSTT
        let ownership = sharedCacheOwnership ?? (usesDefaultSTT ? .shared : SharedCacheOwnership())
        self.sharedCacheOwnership = ownership
        self.ownerToken = ownership.claimNextToken()
        self.localCleaner = localCleaner
        self.localCleanupCleaner = localCleanupCleaner
        self.privateCloudCleaner = privateCloudCleaner
        self.openAICleaner = openAICleaner
        self.privateCloudPrewarmer = privateCloudPrewarmer
        self.privateCloudCacheClearer = privateCloudCacheClearer
        self.openAIKeyChecker = openAIKeyChecker ?? { SharedKeychain.shared.hasOpenAIAPIKey() }
        self.shouldCheckOpenAIKey = openAIKeyChecker != nil || openAICleaner == nil
        self.cohereModelInstalledChecker = cohereModelInstalledChecker ?? { CohereNanoModelStore.installed() != nil }
        self.shouldCheckLocalSpeechModelInstalled = cohereModelInstalledChecker != nil || self.usesDefaultLocalSTTRunner
        self.localCleanupModelInstalledChecker = localCleanupModelInstalledChecker ?? { LocalCleanupModelStore.isInstalled() }
        self.shouldCheckLocalCleanupModelInstalled = localCleanupModelInstalledChecker != nil
            || (self.usesDefaultLocalSTTRunner && localCleanupCleaner == nil)
        self.localSTTWarmupHandler = localSTTWarmupHandler
        self.localCleanupWarmPrewarmer = localCleanupWarmPrewarmer
        self.autoStartDelay = autoStartDelay
        self.config = settingsStore.loadConfig()
        self.heldDictation = settingsStore.loadHeldDictation()
        self.webCapture.onStandbyEnded = { [weak self] in
            self?.handleStandbyMicEndedExternally()
        }
        self.refreshReadinessCaches()
        if self.usesDefaultLocalSTTRunner {
            let sequenceCoordinator = KeyboardWarmupSequenceCoordinator.shared
            self.warmupSequenceObserverID = sequenceCoordinator.addObserver { [weak self] phase in
                self?.updateWarmupSequencePhase(phase)
            }
            if sequenceCoordinator.isActive {
                self.updateWarmupSequencePhase(sequenceCoordinator.phase)
            }
            if sequenceCoordinator.didCompleteSequenceInProcess {
                self.suppressSlowWarmupHintAfterSequence = true
            }

            let runner = KeyboardLocalSTTRunner.shared
            self.speechLoadObserverID = runner.addLoadStateObserver { [weak self] loadState in
                self?.updateSpeechModelWarmupState(
                    isLoading: loadState.isLoading,
                    startedAt: loadState.startedAt,
                    isColdCompile: loadState.isColdCompile
                )
            }
            if runner.isLoadingCohereNano {
                self.updateSpeechModelWarmupState(
                    isLoading: true,
                    startedAt: runner.cohereLoadStartedAt,
                    isColdCompile: runner.isColdCompilingCohereNano
                )
            }

            let cleanupRunner = KeyboardLocalCleanupWarmupRunner.shared
            self.localCleanupWarmupObserverID = cleanupRunner.addObserver { [weak self] loadState in
                self?.updateLocalCleanupWarmupState(loadState)
            }
            if cleanupRunner.isWarmingUp {
                self.updateLocalCleanupWarmupState(cleanupRunner.loadState)
            }
        }
    }

    private func syncRunnerWarmupStates() {
        guard usesDefaultLocalSTTRunner else { return }
        let sequenceCoordinator = KeyboardWarmupSequenceCoordinator.shared
        if sequenceCoordinator.didCompleteSequenceInProcess {
            suppressSlowWarmupHintAfterSequence = true
        }
        if sequenceCoordinator.phase != warmupSequencePhase {
            updateWarmupSequencePhase(sequenceCoordinator.phase)
        }
        let sttState = KeyboardLocalSTTRunner.shared.loadState
        if sttState.isLoading != (speechModelWarmupStartedAt != nil)
            || sttState.isColdCompile != isSpeechModelColdCompiling {
            updateSpeechModelWarmupState(
                isLoading: sttState.isLoading,
                startedAt: sttState.startedAt,
                isColdCompile: sttState.isColdCompile
            )
        }
        let cleanupState = KeyboardLocalCleanupWarmupRunner.shared.loadState
        if cleanupState.isLoading != isLocalCleanupColdCompiling {
            updateLocalCleanupWarmupState(cleanupState)
        }
    }

    func updateWarmupSequencePhase(_ nextPhase: KeyboardWarmupSequenceCoordinator.Phase) {
        let previousPhase = warmupSequencePhase
        guard previousPhase != nextPhase else { return }
        warmupSequencePhase = nextPhase

        switch nextPhase {
        case .speech:
            idleWarmupHintTask?.cancel()
            idleWarmupHintTask = nil
            isSlowWarmupDetected = false
            isPendingColdWarmup = false
            cancelAutoStart()
            syncSharedWarmupInProgress()

        case .cleanup(_, let followedSpeech):
            idleWarmupHintTask?.cancel()
            idleWarmupHintTask = nil
            isSlowWarmupDetected = false
            isPendingColdWarmup = false
            cancelAutoStart()
            syncSharedWarmupInProgress()
            if followedSpeech, case .speech = previousPhase, isKeyboardVisible {
                triggerImpact(.light)
                UIAccessibility.post(
                    notification: .announcement,
                    argument: "Clear Speech ready, optimizing Clear Cleanup"
                )
            }

        case .completed(let includesBoth, let finalStage, _):
            suppressSlowWarmupHintAfterSequence = true
            cancelAutoStart()
            syncSharedWarmupInProgress()
            if isKeyboardVisible {
                triggerImpact(.light)
                let announcement: String = if includesBoth {
                    "Speech and cleanup models ready"
                } else if finalStage == .cleanup {
                    "Clear Cleanup ready"
                } else {
                    "Speech model ready"
                }
                UIAccessibility.post(notification: .announcement, argument: announcement)
            }

        case .idle:
            let didFinishSuccessfully: Bool
            if case .completed = previousPhase {
                didFinishSuccessfully = true
                suppressSlowWarmupHintAfterSequence = true
            } else {
                didFinishSuccessfully = false
            }
            syncSharedWarmupInProgress()
            if didFinishSuccessfully && isKeyboardVisible && hasFullAccess {
                prewarmCaptureAndLocalSTT(hasFullAccess: true, requireVisible: true)
            }
        }
    }

    func updateLocalCleanupWarmupState(_ loadState: KeyboardLocalCleanupWarmupRunner.LoadState) {
        let wasBlocking = isBlockingForLocalCleanupWarmup
        let managedBySequence = warmupSequencePhase.isActive
        if loadState.isLoading {
            isLocalCleanupColdCompiling = true
            localCleanupWarmupStartedAt = loadState.startedAt ?? Date()
            if loadState.followedSpeechWarmup {
                didCompleteSpeechWarmupInCurrentSequence = true
                expectsLocalCleanupAfterSpeechWarmup = true
            }
            syncSharedWarmupInProgress()
            if isBlockingForLocalCleanupWarmup {
                cancelAutoStart()
            }
        } else {
            isLocalCleanupColdCompiling = false
            expectsLocalCleanupAfterSpeechWarmup = false
            didCompleteSpeechWarmupInCurrentSequence = false
            if !state.isProcessing {
                localCleanupWarmupStartedAt = nil
            }
            syncSharedWarmupInProgress()
            if !managedBySequence && wasBlocking && isKeyboardVisible {
                triggerImpact(.light)
                UIAccessibility.post(notification: .announcement, argument: "Clear Cleanup ready")
                if hasFullAccess {
                    prewarmCaptureAndLocalSTT(hasFullAccess: true, requireVisible: true)
                }
            }
        }
    }

    private func syncSharedWarmupInProgress() {
        guard usesDefaultLocalSTTRunner, hasFullAccess else { return }
        if KeyboardWarmupSequenceCoordinator.shared.isActive {
            CohereNanoModelStore.setKeyboardWarmupInProgress(true)
            return
        }
        CohereNanoModelStore.setKeyboardWarmupInProgress(isKeyboardVisible && isBlockingForModelWarmup)
    }

    func updateSpeechModelWarmupState(
        isLoading: Bool,
        startedAt: Date?,
        isColdCompile: Bool = false
    ) {
        let wasBlocking = isBlockingForSpeechModelWarmup
        let managedBySequence = warmupSequencePhase.isActive
        idleWarmupHintTask?.cancel()
        idleWarmupHintTask = nil
        guard isLoading else {
            speechModelWarmupStartedAt = nil
            isSpeechModelColdCompiling = false
            isSlowWarmupDetected = false
            isPendingColdWarmup = false
            if managedBySequence {
                // Sequence coordinator owns the seamless Stage 1 -> Stage 2 handoff, completion
                // beat, haptics, and post-setup prewarming without any intermediate `.idle` gap.
                return
            }
            let willChainCleanup = isKeyboardVisible && willPerformColdLocalCleanupWarmup()
            if willChainCleanup && wasBlocking {
                expectsLocalCleanupAfterSpeechWarmup = true
                didCompleteSpeechWarmupInCurrentSequence = true
            } else if !isLocalCleanupColdCompiling {
                expectsLocalCleanupAfterSpeechWarmup = false
                didCompleteSpeechWarmupInCurrentSequence = false
            }
            syncSharedWarmupInProgress()
            if wasBlocking && isKeyboardVisible {
                triggerImpact(.light)
                UIAccessibility.post(notification: .announcement, argument: "Speech model ready")
            }
            if willChainCleanup {
                prewarmLocalCleanupIfNeeded(followedSpeechWarmup: wasBlocking)
            } else if wasBlocking && isKeyboardVisible && setupIssue == nil {
                webCapture.prewarmIfPermitted(hasFullAccess: true, onReady: nil)
            }
            return
        }
        isPendingColdWarmup = false
        let anchor = startedAt ?? Date()
        speechModelWarmupStartedAt = anchor
        expectsLocalCleanupAfterSpeechWarmup = willPerformColdLocalCleanupWarmup()
        didCompleteSpeechWarmupInCurrentSequence = false
        if isColdCompile {
            isSpeechModelColdCompiling = true
            isSlowWarmupDetected = false
            syncSharedWarmupInProgress()
            // Defer auto-start for this appearance so once one-time optimization finishes,
            // the keyboard stays ready at Dictate rather than surprise-recording ~20 s later.
            cancelAutoStart()
            return
        }
        isSpeechModelColdCompiling = false
        if managedBySequence || suppressSlowWarmupHintAfterSequence {
            // Never pop up a spurious second "One-time setup" screen during a routine post-setup
            // warm reload after the one-time warmup sequence already completed in this process.
            isSlowWarmupDetected = false
            return
        }
        let delay = idleWarmupHintDelay
        if delay <= .zero {
            isSlowWarmupDetected = true
            syncSharedWarmupInProgress()
            cancelAutoStart()
            return
        }
        let elapsed = Date().timeIntervalSince(anchor)
        let delaySeconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
        if elapsed >= delaySeconds {
            isSlowWarmupDetected = true
            syncSharedWarmupInProgress()
            cancelAutoStart()
            return
        }
        let remaining = Duration.seconds(max(0, delaySeconds - elapsed))
        idleWarmupHintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: remaining)
            guard let self,
                  !Task.isCancelled,
                  !self.suppressSlowWarmupHintAfterSequence,
                  !self.warmupSequencePhase.isActive,
                  self.speechModelWarmupStartedAt == anchor else { return }
            self.isSlowWarmupDetected = true
            self.syncSharedWarmupInProgress()
            if !self.state.isActiveCapture && !self.state.isProcessing {
                self.cancelAutoStart()
            }
        }
    }

    // MARK: - Controller Wiring & Lifecycle

    func bind(
        proxyProvider: @escaping () -> UITextDocumentProxy?,
        advanceInputMode: @escaping () -> Void,
        handleInputModeList: @escaping (UIView, UIEvent) -> Void
    ) {
        self.proxyProvider = proxyProvider
        self.advanceInputModeHandler = advanceInputMode
        self.handleInputModeListHandler = handleInputModeList
    }

    func handleLoad(hostView: UIView, hasFullAccess: Bool) {
        sharedCacheOwnership.activeOwnerToken = ownerToken
        attachedHostView = hostView
        if usesDefaultLocalSTTRunner {
            LocalCleanupRuntimeCache.shared.noteLaunchIfNeeded()
        }
        if self.hasFullAccess != hasFullAccess {
            self.hasFullAccess = hasFullAccess
        }
        if hasFullAccess {
            settingsStore.recordKeyboardFullAccessVerified()
            ApplePrivateCloudCleaner.startNetworkMonitoring()
        }
        refreshReadinessCaches()
        webCapture.attach(to: hostView)
        prewarmCaptureAndLocalSTT(hasFullAccess: hasFullAccess, requireVisible: false)
    }

    func handleAppear(
        hostView: UIView,
        hasFullAccess: Bool,
        needsInputModeSwitchKey: Bool
    ) {
        sharedCacheOwnership.activeOwnerToken = ownerToken
        attachedHostView = hostView
        isKeyboardVisible = true
        warmLocalCleanupDismissed.withLock { $0 = false }
        if usesDefaultLocalSTTRunner {
            LocalCleanupRuntimeCache.shared.noteLaunchIfNeeded()
            KeyboardLocalSTTRunner.shared.handleAppear()
            KeyboardWarmupSequenceCoordinator.shared.handleAppear()
        }
        hasAutoStartedThisAppearance = false
        autoStartTask?.cancel()
        autoStartTask = nil
        if self.hasFullAccess != hasFullAccess {
            self.hasFullAccess = hasFullAccess
        }
        if hasFullAccess {
            settingsStore.recordKeyboardFullAccessVerified()
            ApplePrivateCloudCleaner.startNetworkMonitoring()
        }
        if self.needsInputModeSwitchKey != needsInputModeSwitchKey {
            self.needsInputModeSwitchKey = needsInputModeSwitchKey
        }
        refreshEnvironment()
        webCapture.onStandbyEnded = { [weak self] in
            self?.handleStandbyMicEndedExternally()
        }
        // Release any standby mic left behind by a prior controller or when the setting is off.
        if (!config.keepMicReady.isEnabled && (isMicReadyHot || webCapture.isMicInStandby))
            || (webCapture.isMicInStandby && !isMicReadyHot) {
            coolDownStandbyMic()
        }
        syncRunnerWarmupStates()
        prepareDictationHaptics()
        webCapture.attach(to: hostView)
        prewarmCaptureAndLocalSTT(hasFullAccess: hasFullAccess, requireVisible: true)
        prewarmLocalCleanupIfNeeded()
        syncSharedWarmupInProgress()
        sweepOrphanedTempAudioOnce()
    }

    /// Restores keyboard visibility when the host returns active without re-running `viewWillAppear`
    /// (for example after dismissing the first-run microphone alert, Control Center, Face ID, or Notification Center).
    func handleHostDidBecomeActive(
        hostView: UIView,
        hasFullAccess: Bool,
        needsInputModeSwitchKey: Bool
    ) {
        sharedCacheOwnership.activeOwnerToken = ownerToken
        attachedHostView = hostView
        isKeyboardVisible = true
        warmLocalCleanupDismissed.withLock { $0 = false }
        if usesDefaultLocalSTTRunner {
            LocalCleanupRuntimeCache.shared.noteLaunchIfNeeded()
            KeyboardLocalSTTRunner.shared.handleAppear()
            KeyboardWarmupSequenceCoordinator.shared.handleAppear()
        }
        if self.hasFullAccess != hasFullAccess {
            self.hasFullAccess = hasFullAccess
        }
        if hasFullAccess {
            settingsStore.recordKeyboardFullAccessVerified()
            ApplePrivateCloudCleaner.startNetworkMonitoring()
        }
        if self.needsInputModeSwitchKey != needsInputModeSwitchKey {
            self.needsInputModeSwitchKey = needsInputModeSwitchKey
        }
        refreshEnvironment()
        webCapture.onStandbyEnded = { [weak self] in
            self?.handleStandbyMicEndedExternally()
        }
        // Release any standby mic left behind by a prior controller or when the setting is off.
        if (!config.keepMicReady.isEnabled && (isMicReadyHot || webCapture.isMicInStandby))
            || (webCapture.isMicInStandby && !isMicReadyHot) {
            coolDownStandbyMic()
        }
        syncRunnerWarmupStates()
        prepareDictationHaptics()
        webCapture.attach(to: hostView)
        prewarmCaptureAndLocalSTT(hasFullAccess: hasFullAccess, requireVisible: true)
        prewarmLocalCleanupIfNeeded()
        syncSharedWarmupInProgress()
    }

    private func invokeLocalSTTWarmup(for engine: TranscriptionEngine) {
        if let localSTTWarmupHandler {
            localSTTWarmupHandler(engine)
        } else {
            KeyboardLocalSTTRunner.shared.warmUpIfNeeded(for: engine)
        }
    }

    private func prewarmCaptureAndLocalSTT(
        hasFullAccess: Bool,
        requireVisible: Bool
    ) {
        // Never boot WKWebView or start a single-stage cold E5RT compile while setup is still
        // incomplete or models are still downloading — otherwise Clear Speech can start compiling
        // behind "Downloading Models…" before Clear Cleanup lands, locking the process-scoped
        // warmup coordinator into single-stage mode and breaking Twin Dials.
        guard setupIssue == nil else {
            isPendingColdWarmup = false
            return
        }
        let engine = config.transcriptionEngine
        let shouldWarmLocalSTT = usesDefaultLocalSTTRunner || localSTTWarmupHandler != nil

        if localSTTWarmupHandler == nil,
           usesDefaultLocalSTTRunner,
           hasFullAccess {
            if KeyboardWarmupSequenceCoordinator.shared.isActive {
                isPendingColdWarmup = false
                return
            }
            let needsColdSpeech = shouldWarmLocalSTT
                && engine == .cohereNano
                && KeyboardLocalSTTRunner.shared.willPerformColdCohereWarmup()
            let needsColdCleanup = willPerformColdLocalCleanupWarmup()
            if needsColdSpeech || (needsColdCleanup && !KeyboardLocalSTTRunner.shared.isLoadingCohereNano) {
                isPendingColdWarmup = false
                // Defer cold Neural Engine compilation AND WKWebView boot until `viewWillAppear`
                // (`requireVisible == true`) so both models start together visibly in one atomic
                // Twin Dials sequence with zero off-screen race and zero Jetsam overlap.
                guard requireVisible else { return }
                KeyboardWarmupSequenceCoordinator.shared.startIfNeeded(
                    needsSpeech: needsColdSpeech,
                    needsCleanup: needsColdCleanup
                )
                return
            }
            if needsColdCleanup {
                // Cohere Nano is currently running a routine warm load; defer WKWebView and let
                // Clear Local chain cleanly as soon as Cohere finishes.
                isPendingColdWarmup = false
                return
            }
        }

        guard shouldWarmLocalSTT else {
            isPendingColdWarmup = false
            webCapture.prewarmIfPermitted(hasFullAccess: hasFullAccess, onReady: nil)
            return
        }
        if hasFullAccess,
           engine == .cohereNano,
           (localSTTWarmupHandler != nil || CohereNanoModelStore.allowsParallelKeyboardWarmup()) {
            isPendingColdWarmup = false
            // Ample Jetsam headroom (>= 72 MB free): ensure WKWebView is prewarmed first so
            // Dictate is ready immediately, then kick off routine Cohere Nano warm load alongside it.
            webCapture.prewarmIfPermitted(hasFullAccess: hasFullAccess, onReady: nil)
            invokeLocalSTTWarmup(for: engine)
            return
        }
        isPendingColdWarmup = false
        // Under tighter headroom, let WKWebView settle before Cohere Nano measures memory.
        webCapture.prewarmIfPermitted(hasFullAccess: hasFullAccess) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.setupIssue == nil,
                      self.hasFullAccess,
                      (!requireVisible || self.isKeyboardVisible) else { return }
                self.invokeLocalSTTWarmup(for: engine)
            }
        }
    }

    private func willPerformColdLocalCleanupWarmup() -> Bool {
        guard setupIssue == nil,
              usesDefaultLocalSTTRunner,
              localCleanupCleaner == nil,
              hasFullAccess,
              config.needsLocalCleanupModel,
              LocalCleanupModelStore.isInstalled(),
              LocalCleanupModelStore.isKeyboardEligible(),
              !KeyboardWarmupSequenceCoordinator.shared.hasCompletedCleanupInProcessForCurrentInstall(),
              !LocalCleanupModelStore.isKeyboardFullyWarmed(),
              !LocalCleanupModelStore.makeLoadGuard().lastLoadWasInterrupted else {
            return false
        }
        return true
    }

    private func prewarmLocalCleanupIfNeeded(followedSpeechWarmup: Bool = false) {
        guard setupIssue == nil,
              !KeyboardWarmupSequenceCoordinator.shared.isActive,
              !KeyboardLocalCleanupWarmupRunner.shared.isWarmingUp,
              isKeyboardVisible,
              !state.isActiveCapture,
              !state.isProcessing,
              willPerformColdLocalCleanupWarmup() else {
            return
        }
        guard !KeyboardLocalSTTRunner.shared.isLoadingCohereNano else {
            return
        }
        if followedSpeechWarmup {
            KeyboardLocalCleanupWarmupRunner.shared.startIfNeeded(followedSpeechWarmup: true)
        } else {
            KeyboardWarmupSequenceCoordinator.shared.startIfNeeded(
                needsSpeech: false,
                needsCleanup: true
            )
        }
    }

    /// Overlaps a non-blocking, co-resident warm Clear Local reload with active recording so the
    /// ~800 ms Core ML load finishes while the user is speaking rather than inside post-release
    /// `cleanupMs`. Never runs cold E5RT compiles, never evicts Cohere Nano, and never shows the
    /// blocking Twin Dials setup UI.
    private func triggerWarmLocalCleanupPrewarmIfNeeded(for activeConfig: DictationConfig) {
        guard setupIssue == nil,
              activeConfig.needsLocalCleanupModel,
              !KeyboardWarmupSequenceCoordinator.shared.isActive,
              !KeyboardLocalCleanupWarmupRunner.shared.isWarmingUp else {
            return
        }
        if let localCleanupWarmPrewarmer {
            localCleanupWarmPrewarmer()
            return
        }
        guard usesDefaultLocalSTTRunner,
              localCleanupCleaner == nil,
              hasFullAccess,
              warmLocalCleanupPrewarmTask == nil,
              LocalCleanupModelStore.isInstalled(),
              LocalCleanupModelStore.isKeyboardEligible(),
              LocalCleanupModelStore.isKeyboardFullyWarmed(),
              !LocalCleanupModelStore.makeLoadGuard().lastLoadWasInterrupted else {
            return
        }
        warmLocalCleanupDismissed.withLock { $0 = false }
        let dismissedBox = warmLocalCleanupDismissed
        let expectedEpoch = ownerToken
        warmLocalCleanupPrewarmTask = Task { @MainActor [weak self] in
            defer {
                self?.warmLocalCleanupPrewarmTask = nil
            }
            _ = await LocalCleanupRuntimeCache.shared.prewarmWarmIfCoResident(
                shouldAbortBeforeLoad: {
                    dismissedBox.withLock { $0 }
                        || !OnDeviceModelCoordinator.shared.isCurrentOwnerEpoch(expectedEpoch)
                }
            )
        }
    }

    func handleKeyboardAppearanceChanged(_ appearance: UIKeyboardAppearance) {
        if keyboardAppearance != appearance {
            keyboardAppearance = appearance
        }
    }

    func handleDidAppear() {
        guard isKeyboardVisible, !hasAutoStartedThisAppearance else { return }
        // Don't hijack the screen if a held dictation is waiting for one-tap paste
        // or while Cohere Nano is performing its one-time cold Neural Engine optimization.
        guard config.autoStartOnOpen, setupIssue == nil, heldDictation == nil else { return }
        if isBlockingForModelWarmup {
            hasAutoStartedThisAppearance = true
            return
        }
        switch state {
        case .idle, .inserted:
            break
        default:
            return
        }

        autoStartTask?.cancel()
        autoStartTask = Task { @MainActor [weak self] in
            let delay = self?.autoStartDelay ?? .zero
            if delay > .zero {
                try? await Task.sleep(for: delay)
            } else {
                await Task.yield()
            }
            guard let self, !Task.isCancelled else { return }
            guard self.isKeyboardVisible,
                  !self.hasAutoStartedThisAppearance,
                  self.config.autoStartOnOpen,
                  self.setupIssue == nil,
                  self.heldDictation == nil else { return }
            if self.isBlockingForModelWarmup {
                self.hasAutoStartedThisAppearance = true
                return
            }
            switch self.state {
            case .idle, .inserted:
                self.hasAutoStartedThisAppearance = true
                guard self.ensureReadyForDictation(), self.config.autoStartOnOpen, self.heldDictation == nil else { return }
                self.startRecording(locked: true)
            default:
                break
            }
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
        let proxy = visibleProxy
        let documentID = proxy?.safeDocumentIdentifier
        // The field's identity can be briefly missing. Wait for the next change instead of treating
        // that as a different field; insertion, retry and undo all check the identity again.
        if proxy != nil, documentID == nil,
           [activeStreamingSession?.documentIdentifier, lastInsertedDocumentID, retryableDocumentID]
            .contains(where: { $0 != nil }) {
            return
        }
        if let expected = lastInsertedText,
           documentID != lastInsertedDocumentID ||
           !Self.contextMatchesInsertedTail(before: proxy?.documentContextBeforeInput ?? "", inserted: expected) {
            lastInsertedText = nil
        }
        if let retryableDocumentID, documentID != retryableDocumentID {
            dismissError()
        }
        guard let session = activeStreamingSession, !session.isFinished else { return }
        guard let original = session.verifiedProxy(proxy) else {
            hasStreamedPartialText = false
            return
        }
        if session.hasInserted,
           !session.matchesActiveStreamContext(before: original.documentContextBeforeInput ?? "") {
            session.detachWithoutRollback()
            hasStreamedPartialText = false
        }
    }

    func handleDisappear() {
        // Detach before yielding the proxy, including while stopCapture is draining the WAV.
        if state.isProcessing {
            activeStreamingSession?.rollbackOnDisappear(on: visibleProxy)
            hasStreamedPartialText = false
        }
        isKeyboardVisible = false
        warmLocalCleanupDismissed.withLock { $0 = true }
        warmLocalCleanupPrewarmTask?.cancel()
        warmLocalCleanupPrewarmTask = nil
        hasAutoStartedThisAppearance = false
        isPendingColdWarmup = false
        endTrackpadCursorMode()
        syncSharedWarmupInProgress()
        autoStartTask?.cancel()
        autoStartTask = nil
        // Do not cancel an in-flight Core ML warm-up on normal dismiss:
        // MLModel loading is non-interruptible and letting it finish prevents redundant cold loads.
        // Mark the dismissal cleanly so routine OS background termination isn't miscounted as OOM,
        // and stop any pending Stage 1 -> Stage 2 / settle-retry transition from arming `beginLoad()`.
        // Only touch process-wide warmup/load-guard dismissal state when this controller is still
        // the active owner so a disappearing stale VC never disrupts a newly active controller.
        if ownerToken == sharedCacheOwnership.activeOwnerToken {
            KeyboardLocalSTTRunner.shared.handleDisappear()
            KeyboardWarmupSequenceCoordinator.shared.handleDisappear()
            LocalCleanupRuntimeCache.shared.markCleanDismissal()
        }
        // If actively connecting or recording when keyboard dismisses, release the mic cleanly.
        if state.isActiveCapture {
            cancelActiveRecording()
        }
        // Always release any warm standby mic immediately when the keyboard leaves the screen.
        coolDownStandbyMic()
        // Close any suspended JS AudioContext while idle so app switches / screen locks never leave
        // a stale CoreAudio graph that feeds digital zeros on the next appearance.
        if !state.isActiveCapture && !webCapture.isBusy {
            webCapture.resetAudioContextIfIdle(ifAttachedTo: attachedHostView)
        }
        // Delete any failed retryable WAV as soon as the user leaves this keyboard session so
        // temporary audio is never retained across apps or retried into a different field.
        if !state.isActiveCapture && !state.isProcessing {
            clearRetryableAudio()
            if case .error = state {
                statusResetTask?.cancel()
                statusResetTask = nil
                state = .idle
            }
        }
    }

    func handleMemoryWarning() {
        isPendingColdWarmup = false
        warmLocalCleanupDismissed.withLock { $0 = true }
        warmLocalCleanupPrewarmTask?.cancel()
        warmLocalCleanupPrewarmTask = nil
        isLoadingLocalCleanupModel = false
        isLocalCleanupLoadingColdCompile = false
        if !isLocalCleanupColdCompiling {
            localCleanupWarmupStartedAt = nil
        }
        KeyboardLocalCleanupWarmupRunner.shared.handleMemoryWarning()
        KeyboardLocalSTTRunner.shared.handleMemoryWarning()
        syncSharedWarmupInProgress()
        DictationPipeline.handleMemoryWarning()
        privateCloudCacheClearer()
        coolDownStandbyMic()
        if !state.isActiveCapture && !webCapture.isBusy {
            webCapture.teardown()
        }
    }

    func teardown() {
        let wasVisible = isKeyboardVisible
        let wasBusy = state.isActiveCapture || state.isProcessing
        sessionID &+= 1
        cancelWarmStartGrace()
        isKeyboardVisible = false
        warmLocalCleanupDismissed.withLock { $0 = true }
        warmLocalCleanupPrewarmTask?.cancel()
        warmLocalCleanupPrewarmTask = nil
        hasAutoStartedThisAppearance = false
        endTrackpadCursorMode()
        autoStartTask?.cancel()
        autoStartTask = nil
        micStandbyTimerTask?.cancel()
        micStandbyTimerTask = nil
        isMicReadyHot = false
        if ownerToken == sharedCacheOwnership.activeOwnerToken {
            webCapture.releaseStandbyMic()
        }
        startTask?.cancel()
        startTask = nil
        activeStreamingSession?.rollback(on: nil)
        activeStreamingSession = nil
        pipelineTask?.cancel()
        pipelineTask = nil
        statusResetTask?.cancel()
        statusResetTask = nil
        clearTransientStatusNotice()
        idleWarmupHintTask?.cancel()
        idleWarmupHintTask = nil
        speechModelWarmupStartedAt = nil
        isSpeechModelColdCompiling = false
        isSlowWarmupDetected = false
        isPendingColdWarmup = false
        localCleanupWarmupStartedAt = nil
        isLocalCleanupColdCompiling = false
        isLoadingLocalCleanupModel = false
        isLocalCleanupLoadingColdCompile = false
        expectsLocalCleanupAfterSpeechWarmup = false
        didCompleteSpeechWarmupInCurrentSequence = false
        warmupSequencePhase = .idle
        if wasVisible && !KeyboardWarmupSequenceCoordinator.shared.isActive {
            syncSharedWarmupInProgress()
        }
        // Only clear process-wide caches when this instance is still the active controller so a
        // deallocating older `KeyboardViewController` never wipes a newer controller's warmed cache.
        if ownerToken == sharedCacheOwnership.activeOwnerToken {
            privateCloudCacheClearer()
            sharedCacheOwnership.scheduleBatchEvictionIfCoordinated(for: ownerToken)
        }
        if usesDefaultLocalSTTRunner {
            if let id = warmupSequenceObserverID {
                KeyboardWarmupSequenceCoordinator.shared.removeObserver(id)
                warmupSequenceObserverID = nil
            }
            if let id = speechLoadObserverID {
                KeyboardLocalSTTRunner.shared.removeLoadStateObserver(id)
                speechLoadObserverID = nil
            }
            if let id = localCleanupWarmupObserverID {
                KeyboardLocalCleanupWarmupRunner.shared.removeObserver(id)
                localCleanupWarmupObserverID = nil
            }
            if wasBusy && ownerToken == sharedCacheOwnership.activeOwnerToken {
                KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
            }
        }
        clearRetryableAudio()
        webCapture.detach(from: attachedHostView)
        attachedHostView = nil
    }

    func refreshEnvironment() {
        let latestConfig = settingsStore.loadConfig()
        if config != latestConfig {
            config = latestConfig
        }
        let latestHeld = settingsStore.loadHeldDictation()
        if heldDictation != latestHeld {
            heldDictation = latestHeld
        }
        refreshReadinessCaches()
    }

    private func refreshReadinessCaches() {
        let confirmed = settingsStore.hasConfirmedSetupChoice()
        if hasConfirmedSetupChoice != confirmed {
            hasConfirmedSetupChoice = confirmed
        }
        let downloading = settingsStore.isModelDownloadActive()
        if isModelDownloadActive != downloading {
            isModelDownloadActive = downloading
        }
        if shouldCheckLocalSpeechModelInstalled {
            let cohereInstalled = cohereModelInstalledChecker()
            if isCohereModelInstalled != cohereInstalled {
                isCohereModelInstalled = cohereInstalled
            }
        } else if !isCohereModelInstalled {
            isCohereModelInstalled = true
        }
        if shouldCheckLocalCleanupModelInstalled {
            let cleanupInstalled = localCleanupModelInstalledChecker()
            if isLocalCleanupModelInstalled != cleanupInstalled {
                isLocalCleanupModelInstalled = cleanupInstalled
            }
        } else if !isLocalCleanupModelInstalled {
            isLocalCleanupModelInstalled = true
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
        // Direct user interaction on the keyboard confirms it is visible even if a transient
        // resign-active notification (e.g. mic permission sheet) arrived without re-running viewWillAppear.
        isKeyboardVisible = true
        guard ensureReadyForDictation(), !isBlockingForModelWarmup else { return }

        switch state {
        case .idle, .inserted, .error:
            startRecording(locked: false)
        case .connecting, .recording, .transcribing, .cleaningUp:
            break
        }
    }

    func endHoldToTalk(isCancelled: Bool = false, at releaseTime: Date = .now) {
        let elapsed = activeRecordingStartedAt.map { releaseTime.timeIntervalSince($0) } ?? 0

        switch state {
        case .connecting(let locked):
            guard !locked else { return }
            if isCancelled {
                cancelActiveRecording()
                return
            }
            if elapsed < Self.quickTapLockThreshold {
                // Quick tap seamlessly transitions into Hands-Free mode while mic warms up.
                lockHandsFree(.connecting(locked: true))
            } else {
                // User held and released before hardware mic went live; cancel cleanly instead of sending silence.
                cancelActiveRecording()
                showTransientError("Keep holding…", duration: 2.0)
            }

        case .recording(let startedAt, let locked):
            guard !locked else { return }
            if isCancelled {
                // System interruption (e.g. mic permission sheet, Control Center, host scroll)
                // or view detach cancelled the touch — abort cleanly instead of locking Hands-Free
                // or transcribing an interrupted hold.
                cancelActiveRecording()
                return
            }
            if elapsed < Self.quickTapLockThreshold {
                // Quick tap seamlessly transitions into Hands-Free recording instead of erroring.
                lockHandsFree(.recording(startedAt: startedAt, locked: true))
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

    private func lockHandsFree(_ lockedState: DictationState) {
        pendingReleaseWhileStarting = false
        state = lockedState
        if !startedFromStandby { triggerImpact(.medium) }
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
                pendingReleaseWhileStarting = true
            } else {
                stopAndTranscribe()
            }
        default:
            break
        }
    }

    func toggleHandsFreeLock() {
        cancelAutoStart()
        isKeyboardVisible = true
        switch state {
        case .connecting(let locked):
            if locked {
                cancelActiveRecording()
                triggerImpact(.light)
            } else {
                lockHandsFree(.connecting(locked: true))
            }

        case .recording(let startedAt, let locked):
            if locked {
                if isStartingCapture {
                    pendingReleaseWhileStarting = true
                } else {
                    stopAndTranscribe()
                }
            } else {
                lockHandsFree(.recording(startedAt: startedAt, locked: true))
            }

        case .idle, .inserted, .error:
            guard ensureReadyForDictation(), !isBlockingForModelWarmup else { return }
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
            activeStreamingSession?.rollback(on: visibleProxy)
            sessionID &+= 1
            activeStreamingSession = nil
            hasStreamedPartialText = false
            pipelineTask?.cancel()
            pipelineTask = nil
            if usesDefaultLocalSTTRunner {
                KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
            }
            if !isLocalCleanupColdCompiling {
                localCleanupWarmupStartedAt = nil
            }
            isLoadingLocalCleanupModel = false
            isLocalCleanupLoadingColdCompile = false
            if webCapture.isBusy {
                webCapture.cancelCapture()
            }
            coolDownStandbyMic()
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
        guard case .error = state else { return }
        guard let wavURL = retryableWavURL else { return }
        guard let proxy = visibleProxy, proxy.safeDocumentIdentifier == retryableDocumentID else {
            dismissError()
            return
        }
        guard FileManager.default.fileExists(atPath: wavURL.path) else {
            clearRetryableAudio()
            showTransientError("Recording expired. Try again.", duration: 2.5)
            return
        }

        guard ensureReadyForDictation() else { return }

        statusResetTask?.cancel()
        statusResetTask = nil
        retryableAudioExpiryTask?.cancel()
        retryableAudioExpiryTask = nil
        sessionID &+= 1
        let currentSession = sessionID
        activeStreamingSession = StreamingInsertionSession(documentIdentifier: retryableDocumentID)
        retryableDocumentID = nil
        state = .transcribing
        triggerImpact(.light)

        let activeConfig = config
        runPipeline(wavURL: wavURL, config: activeConfig, sessionID: currentSession)
    }

    func openCompanionSettings() {
        if let issue = setupIssue {
            // iOS keyboard extensions cannot open Settings or other apps directly; display
            // clear inline Settings instructions with warning feedback.
            triggerNotification(.warning)
            showTransientError(issue.guidanceText, duration: 5.5)
            return
        }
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
        guard let proxy = visibleProxy else { return }
        let documentID = proxy.safeDocumentIdentifier
        let inserted = Self.formattedInsertion(for: trimmed, contextBeforeInput: proxy.documentContextBeforeInput)
        guard !inserted.isEmpty, proxy.safeDocumentIdentifier == documentID else { return }
        proxy.insertText(inserted)
        lastInsertedDocumentID = documentID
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
        guard let inserted = lastInsertedText, !inserted.isEmpty else { return }
        lastInsertedText = nil
        guard let proxy = visibleProxy, proxy.safeDocumentIdentifier == lastInsertedDocumentID else { return }

        // Match against trailing line/suffix because iOS `documentContextBeforeInput` stops at `\n`
        // and truncates long contexts.
        guard let before = proxy.documentContextBeforeInput,
              Self.contextMatchesInsertedTail(before: before, inserted: inserted) else {
            return
        }

        for _ in 0..<inserted.count {
            guard proxy.safeDocumentIdentifier == lastInsertedDocumentID else { return }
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
        guard !hasStreamedPartialText else { return }
        cancelAutoStart()
        lastInsertedText = nil
        proxyProvider?()?.insertText(" ")
        UIDevice.current.playInputClick()
        triggerImpact(.light)
    }

    func prepareTrackpadHaptics() {
        guard config.hapticsEnabled else { return }
        let medium: UIImpactFeedbackGenerator
        if let cached = impactGenerators[.medium] {
            medium = cached
        } else {
            medium = UIImpactFeedbackGenerator(style: .medium)
            impactGenerators[.medium] = medium
        }
        medium.prepare()
        selectionGenerator.prepare()
    }

    @discardableResult
    func beginTrackpadCursorMode() -> Bool {
        guard !hasStreamedPartialText, !state.isActiveCapture, !state.isProcessing else { return false }
        cancelAutoStart()
        lastInsertedText = nil
        guard !isTrackpadActive else { return true }
        isTrackpadActive = true
        lastTrackpadSelectionHapticAt = nil
        triggerImpact(.medium)
        if config.hapticsEnabled {
            selectionGenerator.prepare()
        }
        UIAccessibility.post(notification: .announcement, argument: "Cursor mode")
        return true
    }

    func moveCursor(byCharacterOffset offset: Int) {
        guard isTrackpadActive,
              offset != 0,
              !hasStreamedPartialText,
              !state.isActiveCapture,
              !state.isProcessing,
              let proxy = proxyProvider?() else { return }
        cancelAutoStart()
        lastInsertedText = nil
        proxy.adjustTextPosition(byCharacterOffset: offset)
        triggerTrackpadSelectionTick()
    }

    func endTrackpadCursorMode() {
        if isTrackpadActive {
            isTrackpadActive = false
        }
        lastTrackpadSelectionHapticAt = nil
    }

    func insertReturn() {
        guard !hasStreamedPartialText else { return }
        cancelAutoStart()
        lastInsertedText = nil
        proxyProvider?()?.insertText("\n")
        UIDevice.current.playInputClick()
        triggerImpact(.light)
    }

    func deleteBackward(withHaptic: Bool = true) {
        guard !hasStreamedPartialText else { return }
        cancelAutoStart()
        lastInsertedText = nil
        proxyProvider?()?.deleteBackward()
        UIDevice.current.playInputClick()
        if withHaptic {
            triggerImpact(.light)
        }
    }

    private static func normalizeHostContext(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
    }

    private static func contextMatchesInsertedTail(before: String, inserted: String) -> Bool {
        let normalizedBefore = normalizeHostContext(before)
        let normalizedInserted = normalizeHostContext(inserted)
        let expectedTail = normalizedInserted.split(separator: "\n", omittingEmptySubsequences: false)
            .last
            .map(String.init) ?? normalizedInserted
        if expectedTail.isEmpty {
            return normalizedBefore.isEmpty
        }
        if normalizedBefore.hasSuffix(expectedTail) {
            return true
        }
        // Host fields may truncate long contexts to a shorter suffix of the current line;
        // require a meaningful minimum suffix length so moving focus to a short unrelated field
        // (e.g. ".") never falsely triggers Undo deletion.
        if normalizedBefore.count >= 16
            && normalizedBefore.count < expectedTail.count
            && expectedTail.hasSuffix(normalizedBefore) {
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

    // MARK: - Smart Spacing & Cursor Context

    static func captureCursorContext(from proxy: UITextDocumentProxy?) -> CursorContext? {
        guard let proxy else { return nil }
        // Never read or transmit surrounding text from password, OTP, or payment fields.
        if proxy.isSecureTextEntry == true {
            return nil
        }
        if let contentType = proxy.textContentType ?? nil {
            let sensitiveTypes: Set<UITextContentType> = [
                .password,
                .newPassword,
                .oneTimeCode,
                .creditCardNumber,
                .creditCardExpiration,
                .creditCardExpirationMonth,
                .creditCardExpirationYear,
                .creditCardSecurityCode,
                .creditCardName,
                .creditCardType,
            ]
            if sensitiveTypes.contains(contentType) {
                return nil
            }
        }
        return CursorContext(
            beforeCursor: proxy.documentContextBeforeInput,
            afterCursor: proxy.documentContextAfterInput
        )
    }

    static func formattedInsertion(for text: String, contextBeforeInput: String?) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard let before = contextBeforeInput, let lastChar = before.last else {
            return trimmed
        }
        let openingBrackets: Set<Character> = ["(", "[", "{", "“", "‘", "«", "¿", "¡"]
        let attachingPunctuation: Set<Character> = [",", ".", "!", "?", ";", ":", ")", "]", "}"]
        if lastChar.isWhitespace || lastChar.isNewline || openingBrackets.contains(lastChar) {
            return trimmed
        }
        if let firstChar = trimmed.first, attachingPunctuation.contains(firstChar) {
            return trimmed
        }
        return " " + trimmed
    }

    // MARK: - Private Recording & Pipeline Flow

    private func ensureReadyForDictation() -> Bool {
        // Take one fresh snapshot per attempt. setupIssue already gates both local models.
        refreshEnvironment()
        if let issue = setupIssue {
            triggerNotification(.warning)
            let message = issue == .fullAccessRequired ? issue.badgeText : issue.guidanceText
            showTransientError(message, duration: issue == .fullAccessRequired ? 3.0 : 4.5)
            return false
        }
        return providerReady(config.provider, localCleanupInstalled: isLocalCleanupModelInstalled)
    }

    // Display only. Expand soft syllables above 0.5% of full scale while keeping
    // room for loud peaks up to roughly the previous saturation point.
    static func waveformEnergy(for peak: Float) -> Float {
        let floor: Float = 0.005
        let ceiling: Float = 0.45
        guard peak > floor else { return 0 }
        return min(1, (sqrt(peak) - sqrt(floor)) / (sqrt(ceiling) - sqrt(floor)))
    }

    private func cancelWarmStartGrace() {
        warmStartGraceTask?.cancel()
        warmStartGraceTask = nil
    }

    private func startRecording(locked: Bool) {
        statusResetTask?.cancel()
        statusResetTask = nil
        startTask?.cancel()
        clearRetryableAudio()
        recentAudioLevels = Self.emptyWaveform

        // Cancel any pending standby cooldown timer while reusing the warm mic stream inside startCapture().
        startedFromStandby = isMicReadyHot || webCapture.isMicInStandby
        micStandbyTimerTask?.cancel()
        micStandbyTimerTask = nil
        isMicReadyHot = false

        sessionID &+= 1
        let currentSession = sessionID
        activeStreamingSession = StreamingInsertionSession(documentIdentifier: visibleProxy?.safeDocumentIdentifier)
        activeRecordingStartedAt = Date()
        isStartingCapture = true
        pendingReleaseWhileStarting = false

        state = .connecting(locked: locked)
        endTrackpadCursorMode()
        if startedFromStandby {
            let deadline = ContinuousClock.now + .milliseconds(150)
            warmStartGraceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard let self, !Task.isCancelled, self.sessionID == currentSession else { return }
                self.warmStartGraceTask = nil
            }
        } else {
            triggerImpact(.soft)
        }

        let activeConfig = config
        if activeConfig.provider == .applePrivateCloud {
            // Overlap PCC server KV-cache prefill with active recording (once the keyboard
            // extension is foregrounded & active, avoiding premature viewWillAppear misses).
            privateCloudPrewarmer(activeConfig)
        }
        let useLiveTranscription = usesDefaultLocalSTTRunner
        if useLiveTranscription {
            // Defer Core ML reload until `onLive` so disk/CPU model loading never contends with
            // `WKWebView` / `getUserMedia` mic activation during the press-to-listening window.
            KeyboardLocalSTTRunner.shared.beginLiveTranscription(config: activeConfig, deferWarmupUntilLive: true)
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
            guard let self, !Task.isCancelled, self.sessionID == currentSession else { return }
            do {
                try await self.webCapture.startCapture(
                    onLive: { [weak self] in
                        guard let self, self.sessionID == currentSession else { return }
                        guard case .connecting(let currentLocked) = self.state else { return }
                        self.state = .recording(startedAt: Date(), locked: currentLocked)
                        // Crisp tactile "Go!" cue the instant CoreAudio begins delivering real frames.
                        self.triggerImpact(.rigid)
                        UIAccessibility.post(notification: .announcement, argument: "Recording")
                        if self.usesDefaultLocalSTTRunner,
                           activeConfig.transcriptionEngine == .cohereNano {
                            KeyboardLocalSTTRunner.shared.warmUpIfNeeded(for: .cohereNano, isUserInitiated: true)
                        }
                        self.triggerWarmLocalCleanupPrewarmIfNeeded(for: activeConfig)
                    },
                    onLevel: { [weak self] peak in
                        guard let self, self.sessionID == currentSession, self.state.isRecording else { return }
                        var updated = self.recentAudioLevels
                        updated.removeFirst()
                        updated.append(Self.waveformEnergy(for: peak))
                        self.recentAudioLevels = updated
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
                   case .recording = self.state {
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

                if let captureError = error as? KeyboardWebCapture.CaptureError {
                    switch captureError {
                    case .cancelled:
                        if self.state.isActiveCapture {
                            self.state = .idle
                        }
                        return
                    case .lockdownModeBlocked:
                        self.triggerNotification(.error)
                        self.showTransientError(captureError.localizedDescription, duration: 5.5)
                        return
                    default:
                        break
                    }
                }
                self.triggerNotification(.error)
                self.showTransientError(error.localizedDescription, duration: 4.0)
            }
        }
    }

    private func cancelActiveRecording() {
        micStandbyTimerTask?.cancel()
        micStandbyTimerTask = nil
        isMicReadyHot = false
        activeStreamingSession = nil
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

    private func handleStandbyMicEndedExternally() {
        guard ownerToken == sharedCacheOwnership.activeOwnerToken else { return }
        micStandbyTimerTask?.cancel()
        micStandbyTimerTask = nil
        isMicReadyHot = false
    }

    func coolDownStandbyMic() {
        micStandbyTimerTask?.cancel()
        micStandbyTimerTask = nil
        isMicReadyHot = false
        if ownerToken == sharedCacheOwnership.activeOwnerToken {
            webCapture.releaseStandbyMic()
        }
    }

    private func scheduleMicStandbyTimer(for duration: KeepMicReadyDuration) {
        micStandbyTimerTask?.cancel()
        micStandbyTimerTask = nil
        guard duration.isEnabled,
              isKeyboardVisible,
              ownerToken == sharedCacheOwnership.activeOwnerToken,
              webCapture.isMicInStandby else {
            coolDownStandbyMic()
            return
        }
        isMicReadyHot = true
        guard let timeout = micStandbyTimeoutProvider(duration) else {
            // `.whileOpen`: stays ready until keyboard dismiss, memory warning, or external track end.
            return
        }
        micStandbyTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled else { return }
            guard !self.state.isActiveCapture else { return }
            self.coolDownStandbyMic()
        }
    }

    private func stopAndTranscribe() {
        guard state.isRecording else { return }

        // Observe a focus change even if the host switches back while audio is draining.
        _ = activeStreamingSession?.verifiedProxy(visibleProxy)
        let currentSession = sessionID
        activeRecordingStartedAt = nil
        isStartingCapture = false
        pendingReleaseWhileStarting = false

        state = .transcribing
        triggerImpact(.light)

        let activeConfig = config
        let shouldKeepMicReady = activeConfig.keepMicReady.isEnabled && isKeyboardVisible && visibleProxy != nil

        pipelineTask?.cancel()
        pipelineTask = Task { @MainActor [weak self] in
            guard let self else { return }

            guard let captureResult = await self.webCapture.stopCapture(keepMicReady: shouldKeepMicReady) else {
                guard self.sessionID == currentSession else { return }
                self.coolDownStandbyMic()
                self.activeStreamingSession = nil
                if self.usesDefaultLocalSTTRunner {
                    KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                }
                self.state = .idle
                return
            }

            guard self.sessionID == currentSession, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: captureResult.wavURL)
                if !self.state.isActiveCapture {
                    self.coolDownStandbyMic()
                }
                return
            }

            guard captureResult.frames > 0, captureResult.durationSeconds >= 0.2 else {
                self.coolDownStandbyMic()
                self.activeStreamingSession = nil
                if self.usesDefaultLocalSTTRunner {
                    KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                }
                try? FileManager.default.removeItem(at: captureResult.wavURL)
                self.showTransientError("Hold a little longer", duration: 2.2)
                return
            }

            if self.webCapture.isMicInStandby {
                if self.isKeyboardVisible && self.config.keepMicReady.isEnabled {
                    self.scheduleMicStandbyTimer(for: activeConfig.keepMicReady)
                } else {
                    self.coolDownStandbyMic()
                }
            }

            self.retryableWavURL = captureResult.wavURL
            self.canRetryLastCapture = true
            self.runPipeline(
                wavURL: captureResult.wavURL,
                config: activeConfig,
                sessionID: currentSession,
                captureMaxPeak: captureResult.maxPeak,
                captureStartupMetrics: captureResult.startupMetrics
            )
        }
    }

    private func runPipeline(
        wavURL: URL,
        config activeConfig: DictationConfig,
        sessionID currentSession: UInt64,
        captureMaxPeak: Float = 1,
        captureStartupMetrics: CaptureStartupMetrics? = nil
    ) {
        guard sessionID == currentSession, let streamSession = activeStreamingSession else {
            try? FileManager.default.removeItem(at: wavURL)
            return
        }
        pipelineTask?.cancel()
        hasStreamedPartialText = false

        let originalProxy = streamSession.verifiedProxy(visibleProxy)
        let cursorContext = activeConfig.provider == .off
            ? nil
            : Self.captureCursorContext(from: originalProxy)
        let beforeLocalCleanupLoad: (@Sendable () async -> Void)?
        if usesDefaultLocalSTTRunner {
            beforeLocalCleanupLoad = {
                await MainActor.run {
                    KeyboardLocalSTTRunner.shared.releaseCachedRuntimeForLocalCleanupIfNeeded()
                }
            }
        } else {
            beforeLocalCleanupLoad = nil
        }

        pipelineTask = Task { @MainActor [weak self] in
            guard let self, self.sessionID == currentSession, self.activeStreamingSession === streamSession else { return }
            defer {
                if self.sessionID == currentSession {
                    self.isLoadingLocalCleanupModel = false
                    self.isLocalCleanupLoadingColdCompile = false
                    if !self.isLocalCleanupColdCompiling {
                        self.localCleanupWarmupStartedAt = nil
                    }
                }
            }

            do {
                let result = try await self.pipeline.run(
                    wavURL: wavURL,
                    config: activeConfig,
                    cursorContext: cursorContext,
                    onStage: { [weak self] stage in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.sessionID == currentSession,
                                  self.activeStreamingSession === streamSession,
                                  self.state.isProcessing else { return }
                            switch stage {
                            case .transcribing:
                                self.state = .transcribing
                            case .cleaningUp:
                                self.state = .cleaningUp
                                if activeConfig.provider == .localCleanup,
                                   self.localCleanupCleaner == nil,
                                   !LocalCleanupModelStore.isKeyboardFullyWarmed() {
                                    self.isLoadingLocalCleanupModel = true
                                    self.isLocalCleanupLoadingColdCompile = true
                                    if self.localCleanupWarmupStartedAt == nil {
                                        self.localCleanupWarmupStartedAt = Date()
                                    }
                                }
                            }
                        }
                    },
                    onPartialCleanup: { [weak self] partialText in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.sessionID == currentSession,
                                  self.activeStreamingSession === streamSession,
                                  self.state.isProcessing else { return }
                            streamSession.applyPartial(partialText, to: self.visibleProxy)
                            self.hasStreamedPartialText = streamSession.hasInserted && !streamSession.isDetached
                        }
                    },
                    onStreamingReset: { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.sessionID == currentSession,
                                  self.activeStreamingSession === streamSession,
                                  self.state.isProcessing else { return }
                            streamSession.resetForFallback(on: self.visibleProxy)
                            self.hasStreamedPartialText = streamSession.hasInserted && !streamSession.isDetached
                        }
                    },
                    localTranscriber: self.localTranscriber,
                    localTranscriberWithEngine: self.localTranscriberWithEngine,
                    localCleaner: self.localCleaner,
                    localCleanupCleaner: self.localCleanupCleaner,
                    beforeLocalCleanupLoad: beforeLocalCleanupLoad,
                    onLocalCleanupLoadingChanged: { [weak self] isLoading in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.sessionID == currentSession,
                                  self.activeStreamingSession === streamSession,
                                  self.state.isProcessing else { return }
                            self.isLoadingLocalCleanupModel = isLoading
                            if isLoading {
                                self.isLocalCleanupLoadingColdCompile = !LocalCleanupModelStore.isKeyboardFullyWarmed()
                                if self.localCleanupWarmupStartedAt == nil {
                                    self.localCleanupWarmupStartedAt = Date()
                                }
                            } else {
                                self.isLocalCleanupLoadingColdCompile = false
                                if !self.isLocalCleanupColdCompiling {
                                    self.localCleanupWarmupStartedAt = nil
                                }
                            }
                        }
                    },
                    privateCloudCleaner: self.privateCloudCleaner,
                    openAICleaner: self.openAICleaner
                )

                guard self.sessionID == currentSession, !Task.isCancelled,
                      self.activeStreamingSession === streamSession else { return }
                self.pipelineTask = nil
                self.activeStreamingSession = nil
                self.hasStreamedPartialText = false

                let cleaned = result.cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else {
                    streamSession.rollback(on: self.visibleProxy)
                    self.coolDownStandbyMic()
                    self.clearRetryableAudio()
                    self.showTransientError("No speech detected", duration: 2.5)
                    return
                }

                // Insert/finalize into the host text field FIRST so the user sees text immediately,
                // before persisting history or deleting the temporary WAV file.
                if let proxy = streamSession.verifiedProxy(self.visibleProxy) {
                    let inserted = streamSession.finalize(with: cleaned, on: proxy)
                    self.lastInsertedDocumentID = streamSession.documentIdentifier
                    if streamSession.didFailDivergentReconciliation {
                        // Divergence couldn't safely delete prior partial in the host field:
                        // preserve the full cleaned text via HeldDictation so nothing is silently lost.
                        self.lastInsertedText = inserted
                        self.heldDictation = self.settingsStore.saveHeldDictation(cleaned)
                        self.triggerNotification(.warning)
                        self.state = .idle
                    } else {
                        self.lastInsertedText = inserted
                        self.triggerNotification(.success)
                        let status: InsertionStatus
                        if result.usedOfflineFallback {
                            status = Self.usedOnDeviceFallback(for: activeConfig, result: result)
                                ? .onDeviceFallback
                                : .rawFallback
                        } else {
                            status = .cleaned
                        }
                        self.showInsertedStatus(status)
                    }
                    // Refresh the standby timer from dictation completion while visible on screen.
                    if self.webCapture.isMicInStandby && self.config.keepMicReady.isEnabled {
                        self.scheduleMicStandbyTimer(for: self.config.keepMicReady)
                    }
                    // Now that capture & pipeline are idle, warm Cohere Nano if deferred during auto-start.
                    KeyboardLocalSTTRunner.shared.warmUpIfNeeded(for: activeConfig.transcriptionEngine)
                } else {
                    // A new field may have no part of the original prefix. Always recover the full text.
                    streamSession.rollback(on: nil)
                    self.coolDownStandbyMic()
                    self.lastInsertedText = nil
                    self.heldDictation = self.settingsStore.saveHeldDictation(cleaned)
                    self.state = .idle
                }

                // Persist history and remove temp WAV after text is already on screen.
                self.clearRetryableAudio()
                if activeConfig.saveHistory {
                    let historyItem = DictationHistoryItem(
                        id: UUID(),
                        createdAt: Date(),
                        rawTranscript: result.rawTranscript,
                        cleanedText: cleaned,
                        transcriptionEngine: result.transcriptionEngine,
                        provider: activeConfig.provider,
                        model: Self.modelLabel(for: activeConfig, result: result),
                        style: activeConfig.style,
                        language: activeConfig.resolvedLanguage.rawValue,
                        transcriptionMs: result.transcriptionMs,
                        cleanupMs: result.cleanupMs,
                        cachedInputTokens: result.cachedInputTokens,
                        fallbackReason: result.usedOfflineFallback ? result.fallbackReason : nil,
                        fallbackDetail: result.usedOfflineFallback ? result.fallbackDetail : nil,
                        attemptedCloudMs: result.usedOfflineFallback ? result.attemptedCloudMs : nil,
                        micStart: captureStartupMetrics,
                        localCleanup: result.localCleanupMetrics
                    )
                    self.settingsStore.appendHistory(historyItem)
                }
            } catch is CancellationError {
                if self.sessionID == currentSession, self.activeStreamingSession === streamSession {
                    streamSession.rollback(on: self.visibleProxy)
                    self.coolDownStandbyMic()
                    self.clearRetryableAudio()
                    self.activeStreamingSession = nil
                    self.hasStreamedPartialText = false
                    if self.usesDefaultLocalSTTRunner {
                        KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                    }
                    self.pipelineTask = nil
                    if self.state.isProcessing {
                        self.triggerNotification(.error)
                        self.showTransientError("Dictation was interrupted — try again", duration: 6.0)
                    }
                }
            } catch {
                guard self.sessionID == currentSession, !Task.isCancelled,
                      self.activeStreamingSession === streamSession else { return }
                let original = streamSession.verifiedProxy(self.visibleProxy)
                streamSession.rollback(on: original)
                self.coolDownStandbyMic()
                self.activeStreamingSession = nil
                self.hasStreamedPartialText = false
                if self.usesDefaultLocalSTTRunner {
                    KeyboardLocalSTTRunner.shared.cancelLiveTranscription()
                }
                self.pipelineTask = nil
                guard let original, original.safeDocumentIdentifier == streamSession.documentIdentifier else {
                    self.clearRetryableAudio()
                    self.state = .idle
                    return
                }
                self.triggerNotification(.error)
                // Keep retryableWavURL briefly on network/API errors so user can tap Retry without
                // re-speaking, while expiring the temporary WAV independently of error readability.
                let isRetryable = Self.isRetryableError(error)
                if isRetryable {
                    self.retryableDocumentID = streamSession.documentIdentifier
                    self.scheduleRetryableAudioExpiry(for: currentSession)
                } else {
                    self.clearRetryableAudio()
                }
                let errorMessage: String
                if let pipelineError = error as? DictationPipelineError,
                   pipelineError == .emptyTranscript,
                   captureMaxPeak == 0 {
                    errorMessage = "No speech detected"
                } else {
                    errorMessage = Self.userFriendlyError(error)
                }
                self.showTransientError(
                    errorMessage,
                    duration: isRetryable ? nil : 4.5
                )
            }
        }
    }

    private func scheduleRetryableAudioExpiry(for expectedSession: UInt64) {
        retryableAudioExpiryTask?.cancel()
        let ttl = retryableAudioTTL
        retryableAudioExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: ttl)
            guard let self, !Task.isCancelled else { return }
            guard self.sessionID == expectedSession, !self.state.isProcessing else { return }
            self.clearRetryableAudio()
        }
    }

    private func clearRetryableAudio() {
        retryableDocumentID = nil
        retryableAudioExpiryTask?.cancel()
        retryableAudioExpiryTask = nil
        if let url = retryableWavURL {
            try? FileManager.default.removeItem(at: url)
            retryableWavURL = nil
        }
        if canRetryLastCapture {
            canRetryLastCapture = false
        }
    }

    private func showInsertedStatus(_ status: InsertionStatus) {
        statusResetTask?.cancel()
        state = .inserted(status)
        let announcement: String = switch status {
        case .cleaned: "Inserted"
        case .onDeviceFallback: "Inserted using on-device cleanup"
        case .rawFallback: "Inserted raw transcript"
        }
        UIAccessibility.post(notification: .announcement, argument: announcement)
        statusResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard let self, !Task.isCancelled else { return }
            if case .inserted = self.state {
                self.state = .idle
            }
        }
    }

    private func showTransientError(_ message: String, duration: TimeInterval? = 3.2) {
        statusResetTask?.cancel()
        statusResetTask = nil
        state = .error(message)
        UIAccessibility.post(notification: .announcement, argument: message)
        guard let duration else { return }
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
        if let cohereError = error as? CohereNanoRuntimeError {
            switch cohereError {
            case .modelNotInstalled, .hardwareUnsupported, .keyboardLoadPaused, .neuralEngineUnavailable:
                return false
            case .lowMemoryHeadroom, .verificationInconclusive, .loadFailed, .invalidResourceSize, .invalidTokenizer, .invalidModelShape, .invalidAudio, .nonFiniteLogits, .missingOutput, .decoderLimitReached:
                return true
            }
        }
        if let localCleanupError = error as? LocalCleanupRuntimeError {
            switch localCleanupError {
            case .modelNotInstalled, .hardwareUnsupported, .keyboardLoadPaused, .neuralEngineUnavailable:
                return false
            case .lowMemoryHeadroom, .prefillUnavailable, .compileLeaseBusy, .verificationInconclusive, .invalidResourceSize, .invalidTokenizer, .invalidModelShape, .nonFiniteLogits, .missingOutput:
                return true
            }
        }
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
        if let openAIError = error as? OpenAIClientError {
            switch openAIError {
            case .chatGPT, .missingAPIKey, .invalidAPIKey, .quotaExceeded:
                return false
            case .rateLimited, .offline, .timedOut, .emptyResponse, .streamError, .httpError, .networkError:
                return true
            }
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
        if let localCleanupError = error as? LocalCleanupRuntimeError {
            return localCleanupError.localizedDescription
        }
        if let openAIError = error as? OpenAIClientError {
            return openAIError.localizedDescription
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

    private func prepareDictationHaptics() {
        guard config.hapticsEnabled else { return }
        for style: UIImpactFeedbackGenerator.FeedbackStyle in [.soft, .rigid] {
            let generator: UIImpactFeedbackGenerator
            if let cached = impactGenerators[style] {
                generator = cached
            } else {
                generator = UIImpactFeedbackGenerator(style: style)
                impactGenerators[style] = generator
            }
            generator.prepare()
        }
    }

    private func triggerImpact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard config.hapticsEnabled else { return }
        if let impactHandler {
            impactHandler(style)
            return
        }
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

    private func triggerTrackpadSelectionTick() {
        guard config.hapticsEnabled else { return }
        let now = ContinuousClock.now
        if let last = lastTrackpadSelectionHapticAt, last.duration(to: now) < .milliseconds(28) {
            return
        }
        lastTrackpadSelectionHapticAt = now
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    private func triggerNotification(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard config.hapticsEnabled else { return }
        notificationGenerator.notificationOccurred(type)
        notificationGenerator.prepare()
    }
}

/// Converts horizontal finger drag deltas into smooth, velocity-scaled character cursor steps
/// for iOS-style spacebar trackpad cursor positioning.
struct SpacebarTrackpadStepper: Sendable {
    static let basePointsPerCharacter: CGFloat = 9.0
    static let slowSpeedThreshold: CGFloat = 220.0
    static let fastSpeedThreshold: CGFloat = 650.0
    static let maxVelocityMultiplier: CGFloat = 2.2

    private var remainder: CGFloat = 0

    mutating func reset() {
        remainder = 0
    }

    mutating func consume(deltaX: CGFloat, deltaTime: TimeInterval) -> Int {
        guard deltaX.isFinite, deltaX != 0 else { return 0 }

        // Instant zero-dead-zone response when reversing direction.
        if (remainder > 0 && deltaX < 0) || (remainder < 0 && deltaX > 0) {
            remainder = 0
        }

        let clampedDT = max(0.004, min(0.1, deltaTime.isFinite ? deltaTime : 0.016))
        let speed = abs(deltaX) / CGFloat(clampedDT)
        let multiplier: CGFloat
        if speed <= Self.slowSpeedThreshold {
            multiplier = 1.0
        } else if speed >= Self.fastSpeedThreshold {
            multiplier = Self.maxVelocityMultiplier
        } else {
            let progress = (speed - Self.slowSpeedThreshold) / (Self.fastSpeedThreshold - Self.slowSpeedThreshold)
            multiplier = 1.0 + progress * (Self.maxVelocityMultiplier - 1.0)
        }

        let pointsPerChar = Self.basePointsPerCharacter / multiplier
        let total = remainder + deltaX
        let rawSteps = Int(trunc(total / pointsPerChar))
        remainder = total - CGFloat(rawSteps) * pointsPerChar
        return rawSteps
    }
}
