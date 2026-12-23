import AVFAudio
import ClearDictationKit
import Foundation
import Observation
import SwiftUI
import UIKit

enum AppRoute: Hashable {
    case settings, historySettings, cleanupFallback, customInstructions, licenses
    case dictionary, snippets, history
    case historyDetail(UUID)
}

enum DictionarySelection: Hashable {
    case general
    case custom(UUID)
}

@MainActor
@Observable
final class AppViewModel {
    enum RootSheet: Identifiable, Equatable {
        case onboarding
        case importTemplate(ClearDictTemplate)

        var id: String {
            switch self {
            case .onboarding:
                "onboarding"
            case .importTemplate(let template):
                "import-\(template.id.uuidString)"
            }
        }
    }

    enum APIKeyValidationState: Equatable {
        case idle
        case validating
        case valid
        case failed(String)
    }

    private static let pendingOnboardingSettingsReturnKey = "cleardictation.onboarding.pendingSettingsReturnAt"
    static let onboardingSettingsReturnTTL: TimeInterval = 5 * 60

    private let settingsStore: DictationSettingsStore
    private let appDefaults: UserDefaults
    private let keychain: SharedKeychain
    private(set) var hardwareProfile: DeviceHardwareProfile
    private let hardwareProfileProvider: (@Sendable () -> DeviceHardwareProfile)?
    private let openAIKeyValidator: @Sendable (String) async throws -> Void
    private let cohereInstalledChecker: @Sendable () -> Bool
    private let localCleanupInstalledChecker: @Sendable () -> Bool
    private let pccAvailabilityProvider: @Sendable () -> ApplePrivateCloudAvailability
    private let keyboardFullAccessProvider: @MainActor () -> Bool
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var configSaveTask: Task<Void, Never>?
    @ObservationIgnored private var keyValidationTask: Task<Void, Never>?
    @ObservationIgnored private var lastPersistedConfig: DictationConfig
    @ObservationIgnored private var queuedRootSheet: RootSheet?
    @ObservationIgnored private var hasPendingRestoredOnboarding = false

    var navigationPath: [AppRoute] = []
    var isEditingScratchpad = false
    var activeRootSheet: RootSheet?
    var importErrorMessage: String?
    var selectedDictionarySelection: DictionarySelection = .general
    var config: DictationConfig
    private(set) var history: [DictationHistoryItem]
    private(set) var heldDictation: HeldDictation?
    private(set) var micPermission: AVAudioApplication.recordPermission
    private(set) var isKeyboardEnabled: Bool
    private(set) var appleAvailability: AppleOnDeviceAvailability
    private(set) var pccAvailability: ApplePrivateCloudAvailability
    private(set) var chatGPTStatus = ChatGPTSessionStore.shared.status
    private(set) var hasOpenAIAPIKey: Bool
    private(set) var isCohereNanoInstalled: Bool
    private(set) var isLocalCleanupInstalled: Bool
    private(set) var hasConfirmedSetupChoice: Bool
    private(set) var openAIKeyValidationState: APIKeyValidationState = .idle
    @ObservationIgnored private var registeredUndos: [WeakUndoAction] = []
    @ObservationIgnored private var historyGeneration = UUID()

    var playgroundText: String = ""

    var scratchpadActionTitle: LocalizedStringKey {
        playgroundText.isEmpty ? "Open Scratchpad" : "Continue Writing"
    }

    var isOnboardingPresented: Bool {
        get {
            if case .onboarding = activeRootSheet { return true }
            return false
        }
        set {
            if newValue {
                presentRootSheet(.onboarding)
            } else if case .onboarding = activeRootSheet {
                activeRootSheet = nil
            }
        }
    }

    var pendingImportTemplate: ClearDictTemplate? {
        get {
            if case .importTemplate(let template) = activeRootSheet {
                return template
            }
            if case .importTemplate(let template) = queuedRootSheet {
                return template
            }
            return nil
        }
        set {
            if let template = newValue {
                presentRootSheet(.importTemplate(template))
            } else {
                if case .importTemplate = activeRootSheet {
                    activeRootSheet = nil
                }
                if case .importTemplate = queuedRootSheet {
                    queuedRootSheet = nil
                }
            }
        }
    }

    init(
        settingsStore: DictationSettingsStore = .shared,
        appDefaults: UserDefaults = .standard,
        keychain: SharedKeychain = .shared,
        hardwareProfile: DeviceHardwareProfile? = nil,
        hardwareProfileProvider: (@Sendable () -> DeviceHardwareProfile)? = nil,
        openAIKeyValidator: @escaping @Sendable (String) async throws -> Void = { key in
            try await OpenAIResponsesClient.validateAPIKey(key)
        },
        micPermission: AVAudioApplication.recordPermission? = nil,
        isKeyboardEnabled: Bool? = nil,
        keyboardFullAccessProvider: (@MainActor () -> Bool)? = nil,
        appleAvailability: AppleOnDeviceAvailability? = nil,
        pccAvailability: ApplePrivateCloudAvailability? = nil,
        pccAvailabilityProvider: (@Sendable () -> ApplePrivateCloudAvailability)? = nil,
        cohereInstalledChecker: (@Sendable () -> Bool)? = nil,
        localCleanupInstalledChecker: (@Sendable () -> Bool)? = nil,
        now: Date = Date()
    ) {
        self.settingsStore = settingsStore
        self.appDefaults = appDefaults
        self.keychain = keychain
        if let hardwareProfileProvider {
            self.hardwareProfileProvider = hardwareProfileProvider
            self.hardwareProfile = hardwareProfileProvider()
        } else if let hardwareProfile {
            self.hardwareProfileProvider = nil
            self.hardwareProfile = hardwareProfile
        } else {
            self.hardwareProfileProvider = { DeviceHardwareProfile.current() }
            self.hardwareProfile = DeviceHardwareProfile.current()
        }
        self.openAIKeyValidator = openAIKeyValidator
        let resolvedCohereChecker = cohereInstalledChecker ?? { CohereNanoModelStore.installed() != nil }
        self.cohereInstalledChecker = resolvedCohereChecker
        let resolvedLocalCleanupChecker = localCleanupInstalledChecker ?? { LocalCleanupModelStore.installed() != nil }
        self.localCleanupInstalledChecker = resolvedLocalCleanupChecker
        let resolvedPCCProvider: @Sendable () -> ApplePrivateCloudAvailability
        if let pccAvailabilityProvider {
            resolvedPCCProvider = pccAvailabilityProvider
        } else if let pccAvailability {
            resolvedPCCProvider = { pccAvailability }
        } else {
            resolvedPCCProvider = { ApplePrivateCloudCleaner.availability() }
        }
        self.pccAvailabilityProvider = resolvedPCCProvider
        let resolvedKeyboardProvider: @MainActor () -> Bool
        if let keyboardFullAccessProvider {
            resolvedKeyboardProvider = keyboardFullAccessProvider
        } else if let isKeyboardEnabled {
            resolvedKeyboardProvider = { isKeyboardEnabled }
        } else {
            resolvedKeyboardProvider = { Self.detectKeyboardFullAccess() }
        }
        self.keyboardFullAccessProvider = resolvedKeyboardProvider
        let loadedConfig = settingsStore.loadConfig()
        self.config = loadedConfig
        self.lastPersistedConfig = loadedConfig
        self.history = settingsStore.loadHistory()
        self.heldDictation = settingsStore.loadHeldDictation()
        self.micPermission = micPermission ?? AVAudioApplication.shared.recordPermission
        self.isKeyboardEnabled = resolvedKeyboardProvider()
        self.appleAvailability = appleAvailability ?? AppleOnDeviceCleaner.availability()
        self.pccAvailability = resolvedPCCProvider()
        self.hasOpenAIAPIKey = keychain.hasOpenAIAPIKey()
        self.isCohereNanoInstalled = resolvedCohereChecker()
        self.isLocalCleanupInstalled = resolvedLocalCleanupChecker()
        self.hasConfirmedSetupChoice = settingsStore.hasConfirmedSetupChoice()
        self.hasPendingRestoredOnboarding = Self.consumePendingOnboardingReturn(from: appDefaults, now: now)
        settingsStore.cleanupLegacyGeminiKeychainIfNeeded(keychain: keychain)
    }

    private static func consumePendingOnboardingReturn(from defaults: UserDefaults, now: Date) -> Bool {
        guard let rawTimestamp = defaults.object(forKey: pendingOnboardingSettingsReturnKey) as? Double else {
            return false
        }
        defaults.removeObject(forKey: pendingOnboardingSettingsReturnKey)
        let elapsed = now.timeIntervalSinceReferenceDate - rawTimestamp
        return elapsed >= -60 && elapsed <= onboardingSettingsReturnTTL
    }

    /// Records that the user jumped to iOS Settings from the Set Up Keyboard sheet so if iOS
    /// terminates and cold-relaunches the app when permissions (e.g. Allow Full Access) change,
    /// the setup sheet is restored with its updated green checkmarks.
    func markPendingOnboardingReturnFromSettings(now: Date = Date()) {
        appDefaults.set(now.timeIntervalSinceReferenceDate, forKey: Self.pendingOnboardingSettingsReturnKey)
    }

    func clearPendingOnboardingReturnFromSettings() {
        appDefaults.removeObject(forKey: Self.pendingOnboardingSettingsReturnKey)
    }

    func presentRestoredOnboardingIfNeeded() {
        guard hasPendingRestoredOnboarding else { return }
        hasPendingRestoredOnboarding = false
        guard activeRootSheet == nil else { return }
        presentRootSheet(.onboarding)
    }

    func presentRootSheet(_ sheet: RootSheet) {
        if activeRootSheet == nil || activeRootSheet == sheet {
            queuedRootSheet = nil
            activeRootSheet = sheet
        } else {
            // Dismiss the current modal cleanly and present the next one in `onDismiss`
            // so UIKit never drops a back-to-back modal presentation.
            queuedRootSheet = sheet
            activeRootSheet = nil
        }
    }

    func presentQueuedRootSheetIfNeeded() {
        guard activeRootSheet == nil, let next = queuedRootSheet else { return }
        queuedRootSheet = nil
        activeRootSheet = next
    }

    // MARK: - Derived Status & Stats

    var isMicGranted: Bool {
        micPermission == .granted
    }

    var isMicDenied: Bool {
        micPermission == .denied
    }

    var currentLanguage: DictationLanguage {
        config.resolvedLanguage
    }

    var availableLanguages: [DictationLanguage] {
        config.availableLanguages
    }

    var effectiveCleanupState: EffectiveCleanupState {
        config.effectiveCleanupState
    }

    var recommendedSpeechEngine: TranscriptionEngine {
        hardwareProfile.recommendedSpeechEngine
    }

    var recommendedCleanupProvider: CleanupProvider {
        hardwareProfile.recommendedCleanupProvider(for: currentLanguage)
    }

    /// Active or remembered cleanup provider if supported on this hardware, or `nil` when cleanup
    /// is off and no supported provider has been selected yet (e.g. `< 8 GB` fresh install).
    var displayActiveProvider: CleanupProvider? {
        config.displayActiveProvider(for: hardwareProfile)
    }

    func isSpeechEngineSupported(_ engine: TranscriptionEngine) -> Bool {
        hardwareProfile.isSpeechEngineSupported(engine)
    }

    func speechEngineUnavailableReason(_ engine: TranscriptionEngine) -> String? {
        hardwareProfile.speechEngineUnavailableReason(engine)
    }

    func isCleanupProviderSupported(_ provider: CleanupProvider) -> Bool {
        hardwareProfile.isCleanupProviderSupported(provider)
    }

    func cleanupProviderUnavailableReason(_ provider: CleanupProvider) -> String? {
        hardwareProfile.cleanupProviderUnavailableReason(provider)
    }

    /// True when the active speech engine is ready on this device.
    var isSpeechReady: Bool {
        switch config.transcriptionEngine {
        case .cohereNano:
            isCohereNanoInstalled && hardwareProfile.supportsCohereNano
        case .appleSpeech:
            true
        }
    }

    /// True when the active cleanup mode is ready to use on this device.
    var isCleanupReady: Bool {
        switch config.provider {
        case .applePrivateCloud:
            pccAvailability.isAvailable
        case .localCleanup:
            isLocalCleanupInstalled && hardwareProfile.supportsClearLocal
        case .appleIntelligence:
            appleAvailability.isAvailable
        case .chatGPT:
            chatGPTStatus.account != nil && chatGPTStatus.issue == nil
        case .openAIFast:
            hasOpenAIAPIKey
        case .off:
            true
        }
    }

    var isChatGPTConnected: Bool {
        chatGPTStatus.account != nil && chatGPTStatus.issue == nil
    }

    var onboardingSetupPlan: OnboardingSetupPlan {
        OnboardingSetupPlan.resolve(
            hardware: hardwareProfile,
            language: currentLanguage,
            pccAvailability: pccAvailability,
            isCohereInstalled: isCohereNanoInstalled,
            isClearLocalInstalled: isLocalCleanupInstalled,
            isChatGPTConnected: isChatGPTConnected
        )
    }

    /// False when this device's hardware does not support Apple Intelligence / Private Cloud Compute
    /// and an Apple cleanup mode is selected. ChatGPT and OpenAI Fast are supported on any device,
    /// and Clear Cleanup requires an 8 GB+ iPhone.
    var isAppleCleanupSupported: Bool {
        switch config.provider {
        case .applePrivateCloud:
            hardwareProfile.supportsApplePrivateCloud
                && pccAvailability != .deviceNotEligible
                && pccAvailability != .requiresIOS27
        case .localCleanup:
            hardwareProfile.supportsClearLocal
        case .appleIntelligence:
            hardwareProfile.supportsAppleOnDevice
                && appleAvailability != .deviceNotEligible
                && appleAvailability != .unsupportedPlatform
        case .chatGPT, .openAIFast:
            true
        case .off:
            (hardwareProfile.supportsApplePrivateCloud && pccAvailability != .deviceNotEligible && pccAvailability != .requiresIOS27)
                || (hardwareProfile.supportsAppleOnDevice && appleAvailability != .deviceNotEligible && appleAvailability != .unsupportedPlatform)
                || hardwareProfile.supportsClearLocal
        }
    }

    /// True when the device supports Apple AI cleanup, but user action or readiness is still pending.
    var needsCleanupAttention: Bool {
        isAppleCleanupSupported && !isCleanupReady
    }

    var isModelsAndSetupReady: Bool {
        hasConfirmedSetupChoice && isSpeechReady && isCleanupReady
    }

    var totalSetupSteps: Int {
        3
    }

    var completedSetupSteps: Int {
        (isMicGranted ? 1 : 0)
            + (isKeyboardEnabled ? 1 : 0)
            + (isModelsAndSetupReady ? 1 : 0)
    }

    var isSetupComplete: Bool {
        isMicGranted && isKeyboardEnabled && isModelsAndSetupReady
    }

    func sortedVocabularyEntries(for selection: DictionarySelection) -> [(term: String, rule: String)] {
        let map: [String: String]
        switch selection {
        case .general:
            map = config.vocabulary
        case .custom(let id):
            map = customDictionary(for: id)?.entries ?? [:]
        }
        return map
            .map { (term: $0.key, rule: $0.value) }
            .sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
    }

    var sortedSnippets: [DictationSnippet] {
        config.snippets.sorted {
            $0.trigger.localizedCaseInsensitiveCompare($1.trigger) == .orderedAscending
        }
    }

    func customDictionary(for id: UUID) -> CustomDictionary? {
        config.customDictionaries.first { $0.id == id }
    }

    // MARK: - Accessibility, Alerts & System Undo

    private final class UndoAction {
        let canRestore: @MainActor (AppViewModel) -> Bool
        var restore: (@MainActor (AppViewModel) -> Void)?

        init(
            canRestore: @escaping @MainActor (AppViewModel) -> Bool,
            restore: @escaping @MainActor (AppViewModel) -> Void
        ) {
            self.canRestore = canRestore
            self.restore = restore
        }
    }

    private struct WeakUndoAction {
        weak var action: UndoAction?
    }

    func announce(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }

    func presentImportError(_ error: Error) {
        let message = error.localizedDescription
        importErrorMessage = message
        announce(message)
    }

    private func registerUndo(
        actionName: String,
        canRestore: @escaping @MainActor (AppViewModel) -> Bool = { _ in true },
        restore: @escaping @MainActor (AppViewModel) -> Void
    ) {
        guard let undoManager else { return }
        let action = UndoAction(canRestore: canRestore, restore: restore)
        registeredUndos.removeAll { $0.action == nil }
        registeredUndos.append(WeakUndoAction(action: action))
        undoManager.registerUndo(withTarget: self) { model in
            model.performUndo(action)
        }
        undoManager.setActionName(actionName)
    }

    private func discardObsoleteUndos() {
        registeredUndos.removeAll { entry in
            guard let action = entry.action else { return true }
            if !action.canRestore(self) {
                action.restore = nil
                return true
            }
            return false
        }
    }

    private func performUndo(_ action: UndoAction) {
        guard let restore = action.restore else { return }
        action.restore = nil
        if action.canRestore(self) { restore(self) }
    }

    // MARK: - Live Refresh & Deep Links

    func refreshLiveState() {
        let latestMic = AVAudioApplication.shared.recordPermission
        if micPermission != latestMic {
            micPermission = latestMic
        }
        let latestKB = keyboardFullAccessProvider()
        if isKeyboardEnabled != latestKB {
            isKeyboardEnabled = latestKB
        }
        let latestApple = AppleOnDeviceCleaner.availability()
        if appleAvailability != latestApple {
            appleAvailability = latestApple
        }
        let latestPCC = pccAvailabilityProvider()
        if pccAvailability != latestPCC {
            pccAvailability = latestPCC
        }
        refreshChatGPTStatus()
        let latestHasOpenAIKey = keychain.hasOpenAIAPIKey()
        if hasOpenAIAPIKey != latestHasOpenAIKey {
            hasOpenAIAPIKey = latestHasOpenAIKey
            if !latestHasOpenAIKey {
                openAIKeyValidationState = .idle
            }
        }
        if let hardwareProfileProvider {
            let latestProfile = hardwareProfileProvider()
            if hardwareProfile != latestProfile {
                hardwareProfile = latestProfile
            }
        }
        let latestCohereInstalled = cohereInstalledChecker()
        if isCohereNanoInstalled != latestCohereInstalled {
            isCohereNanoInstalled = latestCohereInstalled
        }
        let latestLocalCleanupInstalled = localCleanupInstalledChecker()
        if isLocalCleanupInstalled != latestLocalCleanupInstalled {
            isLocalCleanupInstalled = latestLocalCleanupInstalled
        }
        let latestSetupConfirmed = settingsStore.hasConfirmedSetupChoice()
        if hasConfirmedSetupChoice != latestSetupConfirmed {
            hasConfirmedSetupChoice = latestSetupConfirmed
        }
        flushPendingConfigSave()
        let latestConfig = settingsStore.loadConfig()
        if latestConfig != config {
            lastPersistedConfig = latestConfig
            config = latestConfig
        }
        refreshHistory()
    }

    func refreshHistory() {
        let latestHistory = settingsStore.loadHistory()
        if history != latestHistory {
            history = latestHistory
        }
        let latestHeld = settingsStore.loadHeldDictation()
        if heldDictation != latestHeld {
            heldDictation = latestHeld
        }
    }

    func show(_ route: AppRoute) {
        isEditingScratchpad = false
        navigationPath = [route]
    }

    func showScratchpad(editing: Bool = true) {
        navigationPath = []
        isEditingScratchpad = editing
    }

    func handleDeepLink(_ url: URL) {
        hasPendingRestoredOnboarding = false
        clearPendingOnboardingReturnFromSettings()
        if url.isFileURL {
            importTemplate(fromFileURL: url, cleanInboxCopy: true)
            return
        }
        guard url.scheme?.lowercased() == "cleardictation" else { return }
        let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTarget: String
        if let host, !host.isEmpty {
            rawTarget = host
        } else {
            rawTarget = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        let target = rawTarget.lowercased()
        if target == "setup" || target == "onboarding" {
            presentRootSheet(.onboarding)
            return
        }
        queuedRootSheet = nil
        activeRootSheet = nil
        switch target {
        case "settings", "keys", "cleanup", "style", "prompt", "dictation":
            show(.settings)
        case "dictionary", "vocab", "vocabulary":
            show(.dictionary)
        case "snippets", "snippet":
            show(.snippets)
        case "history", "privacy":
            show(.history)
        case "scratchpad", "playground":
            showScratchpad()
        default:
            showScratchpad(editing: false)
        }
    }

    // MARK: - Permissions

    func requestMicrophonePermission() async {
        _ = await AVAudioApplication.requestRecordPermission()
        micPermission = AVAudioApplication.shared.recordPermission
    }

    // MARK: - Persistence

    func saveConfig(explicitlyChangedCleanup: Bool = false) {
        configSaveTask?.cancel()
        configSaveTask = nil
        guard explicitlyChangedCleanup || config != lastPersistedConfig else { return }
        // 3-way merge keyboard-mutable preferences (style, language, & cleanup provider pair) against disk
        // so editing Dictionary/History/Settings in-app never clobbers changes made in the keyboard extension.
        var merged = config
        let diskConfig = settingsStore.loadConfig()
        let appEditedCleanup = explicitlyChangedCleanup
            || merged.provider != lastPersistedConfig.provider
            || merged.lastActiveProvider != lastPersistedConfig.lastActiveProvider
        let diskEditedCleanup = diskConfig.provider != lastPersistedConfig.provider
            || diskConfig.lastActiveProvider != lastPersistedConfig.lastActiveProvider
        if merged.style == lastPersistedConfig.style && diskConfig.style != lastPersistedConfig.style {
            merged.style = diskConfig.style
        }
        if merged.language == lastPersistedConfig.language
            && merged.rememberedAutoLanguage == lastPersistedConfig.rememberedAutoLanguage
            && (diskConfig.language != lastPersistedConfig.language
                || diskConfig.rememberedAutoLanguage != lastPersistedConfig.rememberedAutoLanguage) {
            merged.language = diskConfig.language
            merged.rememberedAutoLanguage = diskConfig.rememberedAutoLanguage
        }
        if !appEditedCleanup && diskEditedCleanup {
            merged.provider = diskConfig.provider
            merged.lastActiveProvider = diskConfig.lastActiveProvider
        }
        if !merged.supportsAutoLanguage && DictationLanguage.resolved(from: merged.language) == .auto {
            merged.language = DictationLanguage.english.rawValue
            merged.rememberedAutoLanguage = true
        }
        lastPersistedConfig = merged
        if config != merged {
            config = merged
        }
        if !hasConfirmedSetupChoice {
            settingsStore.setSetupChoiceConfirmed(false)
        }
        settingsStore.saveConfig(merged)
        discardObsoleteUndos()
    }

    func scheduleSaveConfig() {
        guard config != lastPersistedConfig else { return }
        configSaveTask?.cancel()
        configSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            self.saveConfig()
        }
    }

    func flushPendingConfigSave() {
        guard configSaveTask != nil else { return }
        saveConfig()
    }

    func confirmSetupChoice() {
        if !hasConfirmedSetupChoice {
            hasConfirmedSetupChoice = true
        }
        settingsStore.setSetupChoiceConfirmed(true)
    }

    func commitSetupOption(_ option: OnboardingSetupOption) {
        syncCleanupFromDiskIfUnedited()
        syncLanguageFromDiskIfUnedited()
        confirmSetupChoice()
        config.applyTranscriptionEngineChange(option.speechEngine)
        config.applyProviderChange(option.cleanupProvider)
        saveConfig(explicitlyChangedCleanup: true)
        if option.cleanupProvider == .applePrivateCloud {
            pccAvailability = pccAvailabilityProvider()
        }
        triggerLightHaptic()
        announce("Selected \(option.title)")
    }

    func selectTranscriptionEngine(_ engine: TranscriptionEngine) {
        syncCleanupFromDiskIfUnedited()
        syncLanguageFromDiskIfUnedited()
        confirmSetupChoice()
        guard config.transcriptionEngine != engine else { return }
        config.applyTranscriptionEngineChange(engine)
        saveConfig()
        triggerLightHaptic()
        announce("Speech: \(engine.shortName)")
    }

    func selectLanguage(_ language: DictationLanguage) {
        let wasBypassed = config.isCleanupBypassedForLanguage
        let previousResolved = config.resolvedLanguage
        let previousRaw = config.language
        let previousRememberedAuto = config.rememberedAutoLanguage
        config.applyLanguageSelection(language)
        guard config.resolvedLanguage != previousResolved
                || config.language != previousRaw
                || config.rememberedAutoLanguage != previousRememberedAuto else {
            return
        }
        saveConfig()
        guard config.resolvedLanguage != previousResolved else { return }
        triggerLightHaptic()
        if config.isCleanupBypassedForLanguage {
            announce("Spanish, speech only. Clear Cleanup supports English only.")
        } else if wasBypassed && config.isEffectiveCleanupActive {
            announce("English, \(config.style.displayName) cleanup.")
        } else {
            announce("Language: \(config.resolvedLanguage.displayName)")
        }
    }

    func switchToEnglishAndResumeCleanup() {
        syncCleanupFromDiskIfUnedited()
        config.applyLanguageSelection(.english)
        saveConfig()
        triggerLightHaptic()
        announce("English, \(config.style.displayName) cleanup.")
    }

    @discardableResult
    func switchToEnglishAndSelectStyle(_ style: DictationStyle) -> Bool {
        syncCleanupFromDiskIfUnedited()
        let wasOff = !config.isCleanupEnabled
        if wasOff && displayActiveProvider == nil {
            return false
        }
        config.switchToEnglishAndEnableStyle(style)
        saveConfig(explicitlyChangedCleanup: wasOff)
        triggerLightHaptic()
        announce("English, \(style.displayName) cleanup.")
        return true
    }

    /// Locks in the resolved fresh-install defaults in shared App Group storage if no config has
    /// been saved yet (so starting a model download keeps companion app and keyboard aligned even
    /// if free storage drops afterward).
    func persistInitialConfigIfUnset() {
        confirmSetupChoice()
        _ = settingsStore.persistConfigIfUnset(config)
    }

    /// Switches immediately to Apple Private Cloud (and optionally built-in Apple Speech when
    /// Clear Speech is not yet installed) so users on 8 GB+ hardware can start dictating without
    /// waiting for pending model downloads.
    func startWithoutDownloadsUsingAppleCloud(switchSpeechToApple: Bool = true) {
        syncCleanupFromDiskIfUnedited()
        syncLanguageFromDiskIfUnedited()
        confirmSetupChoice()
        if switchSpeechToApple {
            config.applyTranscriptionEngineChange(.appleSpeech)
        }
        config.applyProviderChange(.applePrivateCloud)
        saveConfig(explicitlyChangedCleanup: true)
        pccAvailability = pccAvailabilityProvider()
        triggerLightHaptic()
        announce(
            switchSpeechToApple
                ? "Using Apple Speech and Apple Private Cloud"
                : "Using Apple Private Cloud"
        )
    }

    /// Switches to the hardware-recommended defaults (e.g. when a restored config selected an
    /// unsupported local model on a `< 8 GB` iPhone).
    func switchToHardwareRecommendedModels() {
        syncCleanupFromDiskIfUnedited()
        syncLanguageFromDiskIfUnedited()
        confirmSetupChoice()
        let recommendedSpeech = hardwareProfile.recommendedSpeechEngine
        let recommendedCleanup = hardwareProfile.recommendedCleanupProvider(for: currentLanguage)
        config.applyTranscriptionEngineChange(recommendedSpeech)
        config.applyProviderChange(recommendedCleanup)
        saveConfig(explicitlyChangedCleanup: true)
        if recommendedCleanup == .applePrivateCloud {
            pccAvailability = pccAvailabilityProvider()
        }
        triggerLightHaptic()
        announce("Switched to recommended models")
    }

    private func syncCleanupFromDiskIfUnedited() {
        let disk = settingsStore.loadConfig()
        let appEditedCleanup = config.provider != lastPersistedConfig.provider
            || config.lastActiveProvider != lastPersistedConfig.lastActiveProvider
        if !appEditedCleanup {
            if disk.provider != config.provider || disk.lastActiveProvider != config.lastActiveProvider {
                config.provider = disk.provider
                config.lastActiveProvider = disk.lastActiveProvider
                lastPersistedConfig.provider = disk.provider
                lastPersistedConfig.lastActiveProvider = disk.lastActiveProvider
            }
        }
    }

    private func syncLanguageFromDiskIfUnedited() {
        let disk = settingsStore.loadConfig()
        let appEditedLanguage = config.language != lastPersistedConfig.language
            || config.rememberedAutoLanguage != lastPersistedConfig.rememberedAutoLanguage
        if !appEditedLanguage {
            if disk.language != config.language || disk.rememberedAutoLanguage != config.rememberedAutoLanguage {
                config.language = disk.language
                config.rememberedAutoLanguage = disk.rememberedAutoLanguage
                lastPersistedConfig.language = disk.language
                lastPersistedConfig.rememberedAutoLanguage = disk.rememberedAutoLanguage
            }
        }
    }

    func selectProvider(_ newProvider: CleanupProvider) {
        syncCleanupFromDiskIfUnedited()
        syncLanguageFromDiskIfUnedited()
        confirmSetupChoice()
        guard config.provider != newProvider else { return }
        config.applyProviderChange(newProvider)
        saveConfig(explicitlyChangedCleanup: true)
        if newProvider == .applePrivateCloud {
            pccAvailability = pccAvailabilityProvider()
        }
        triggerLightHaptic()
        announce("Cleanup: \(newProvider.displayName)")
    }

    /// Updates the remembered active cleanup provider from Settings. When cleanup is currently enabled,
    /// switches immediately; when cleanup is off, updates `lastActiveProvider` without turning cleanup on.
    func selectActiveProvider(_ newProvider: CleanupProvider) {
        guard newProvider != .off else {
            setCleanupEnabled(false)
            return
        }
        syncCleanupFromDiskIfUnedited()
        syncLanguageFromDiskIfUnedited()
        confirmSetupChoice()
        if config.isCleanupEnabled {
            guard config.provider != newProvider else { return }
            config.applyProviderChange(newProvider)
        } else {
            guard config.lastActiveProvider != newProvider else { return }
            config.lastActiveProvider = newProvider
        }
        saveConfig(explicitlyChangedCleanup: true)
        if newProvider == .applePrivateCloud {
            pccAvailability = pccAvailabilityProvider()
        }
        triggerLightHaptic()
        announce("Cleanup provider: \(newProvider.displayName)")
    }

    @discardableResult
    func selectStyle(_ style: DictationStyle) -> Bool {
        syncCleanupFromDiskIfUnedited()
        let wasOff = !config.isCleanupEnabled
        if wasOff && displayActiveProvider == nil {
            return false
        }
        guard wasOff || config.style != style else { return true }
        if wasOff {
            config.setCleanupEnabled(true)
        }
        config.style = style
        saveConfig(explicitlyChangedCleanup: wasOff)
        triggerLightHaptic()
        announce(wasOff ? "Cleanup on, Style: \(style.displayName)" : "Style: \(style.displayName)")
        return true
    }

    @discardableResult
    func setCleanupEnabled(_ enabled: Bool) -> Bool {
        syncCleanupFromDiskIfUnedited()
        syncLanguageFromDiskIfUnedited()
        if enabled && !config.isCleanupEnabled && displayActiveProvider == nil {
            return false
        }
        guard config.isCleanupEnabled != enabled else { return true }
        config.setCleanupEnabled(enabled)
        saveConfig(explicitlyChangedCleanup: true)
        if enabled && config.provider == .applePrivateCloud {
            pccAvailability = pccAvailabilityProvider()
        }
        triggerLightHaptic()
        if config.isCleanupBypassedForLanguage {
            announce("Spanish, speech only. Clear Cleanup supports English only.")
        } else {
            announce(enabled ? "Cleanup: \(config.provider.displayName)" : "Cleanup: Off")
        }
        return true
    }

    private func triggerLightHaptic() {
        guard config.hapticsEnabled else { return }
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred()
    }

    func clearCustomInstructions() {
        config.customInstructions = ""
        saveConfig()
        announce("Custom instructions cleared")
    }

    func refreshChatGPTStatus() {
        chatGPTStatus = ChatGPTSessionStore.shared.status
    }

    // MARK: - Optional BYOK OpenAI API Key

    @discardableResult
    func saveOpenAIAPIKey(_ rawKey: String) -> Bool {
        let cleaned = trimmed(rawKey)
        guard !cleaned.isEmpty else { return false }
        keyValidationTask?.cancel()
        keyValidationTask = nil
        do {
            try keychain.saveOpenAIAPIKey(cleaned)
            hasOpenAIAPIKey = true
            openAIKeyValidationState = .idle
            triggerLightHaptic()
            announce("OpenAI API key saved")
            return true
        } catch {
            openAIKeyValidationState = .failed(error.localizedDescription)
            announce(error.localizedDescription)
            return false
        }
    }

    func removeOpenAIAPIKey() {
        keyValidationTask?.cancel()
        keyValidationTask = nil
        do {
            try keychain.deleteOpenAIAPIKey()
            hasOpenAIAPIKey = false
            openAIKeyValidationState = .idle
            triggerLightHaptic()
            announce("OpenAI API key removed")
        } catch {
            openAIKeyValidationState = .failed(error.localizedDescription)
            announce(error.localizedDescription)
        }
    }

    @discardableResult
    func validateOpenAIAPIKey(draft: String = "") async -> Bool {
        keyValidationTask?.cancel()
        let cleanedDraft = trimmed(draft)
        let candidate = cleanedDraft.isEmpty ? (keychain.loadOpenAIAPIKey() ?? "") : cleanedDraft
        let resolved = trimmed(candidate)
        guard !resolved.isEmpty else {
            openAIKeyValidationState = .failed(OpenAIClientError.missingAPIKey.localizedDescription)
            return false
        }

        openAIKeyValidationState = .validating
        let validator = openAIKeyValidator
        let task = Task<Result<Void, Error>, Never> {
            do {
                try await validator(resolved)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        keyValidationTask = Task { _ = await task.value }
        let outcome = await task.value
        keyValidationTask = nil

        switch outcome {
        case .success:
            if !cleanedDraft.isEmpty {
                do {
                    try keychain.saveOpenAIAPIKey(cleanedDraft)
                } catch {
                    openAIKeyValidationState = .failed(error.localizedDescription)
                    announce(error.localizedDescription)
                    return false
                }
            }
            hasOpenAIAPIKey = keychain.hasOpenAIAPIKey()
            openAIKeyValidationState = .valid
            triggerLightHaptic()
            announce("OpenAI API key verified")
            return true
        case .failure(let error):
            if error is CancellationError {
                if openAIKeyValidationState == .validating {
                    openAIKeyValidationState = .idle
                }
                return false
            }
            openAIKeyValidationState = .failed(error.localizedDescription)
            announce(error.localizedDescription)
            return false
        }
    }

    // MARK: - Vocabulary & Custom Dictionaries

    func upsertVocabularyTerm(
        in selection: DictionarySelection = .general,
        originalTerm: String? = nil,
        term: String,
        rule: String
    ) {
        let cleanedTerm = trimmed(term)
        guard !cleanedTerm.isEmpty else { return }
        let cleanedRule = trimmed(rule)
        let normalizedTarget = normalizedLookupKey(cleanedTerm)

        switch selection {
        case .general:
            if let originalTerm, originalTerm != cleanedTerm {
                config.vocabulary.removeValue(forKey: originalTerm)
            }
            removeCaseCollidingKeys(matching: normalizedTarget, except: cleanedTerm, from: &config.vocabulary)
            config.vocabulary[cleanedTerm] = cleanedRule
        case .custom(let id):
            guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
            if let originalTerm, originalTerm != cleanedTerm {
                config.customDictionaries[index].entries.removeValue(forKey: originalTerm)
            }
            removeCaseCollidingKeys(
                matching: normalizedTarget,
                except: cleanedTerm,
                from: &config.customDictionaries[index].entries
            )
            config.customDictionaries[index].entries[cleanedTerm] = cleanedRule
        }

        saveConfig()
        announce(originalTerm == nil ? "Added to dictionary" : "Updated dictionary term")
    }

    func deleteVocabularyTerm(_ term: String, in selection: DictionarySelection = .general) {
        let removedRule: String?
        switch selection {
        case .general:
            removedRule = config.vocabulary.removeValue(forKey: term)
        case .custom(let id):
            guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
            removedRule = config.customDictionaries[index].entries.removeValue(forKey: term)
        }
        guard let removedRule else { return }
        saveConfig()
        let key = normalizedLookupKey(term)
        registerUndo(actionName: "Delete Term", canRestore: { model in
            let entries: [String: String]
            switch selection {
            case .general: entries = model.config.vocabulary
            case .custom(let id):
                guard let dictionary = model.customDictionary(for: id) else { return false }
                entries = dictionary.entries
            }
            return !entries.keys.contains { model.normalizedLookupKey($0) == key }
        }) { model in
            model.upsertVocabularyTerm(in: selection, term: term, rule: removedRule)
        }
        announce("Deleted \"\(term)\"")
    }

    func moveVocabularyTerm(
        _ term: String,
        rule: String,
        from source: DictionarySelection,
        to destination: DictionarySelection
    ) {
        guard source != destination else { return }

        // Validate destination exists BEFORE mutating source so a missing dictionary never causes data loss.
        let destinationIndex: Int?
        let destinationName: String
        switch destination {
        case .general:
            destinationIndex = nil
            destinationName = "General"
        case .custom(let id):
            guard let idx = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
            destinationIndex = idx
            destinationName = config.customDictionaries[idx].name
        }

        switch source {
        case .general:
            config.vocabulary.removeValue(forKey: term)
        case .custom(let id):
            guard let sourceIdx = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
            config.customDictionaries[sourceIdx].entries.removeValue(forKey: term)
        }

        let normalizedTerm = normalizedLookupKey(term)
        if let destIdx = destinationIndex {
            removeCaseCollidingKeys(
                matching: normalizedTerm,
                except: term,
                from: &config.customDictionaries[destIdx].entries
            )
            config.customDictionaries[destIdx].entries[term] = rule
        } else {
            removeCaseCollidingKeys(matching: normalizedTerm, except: term, from: &config.vocabulary)
            config.vocabulary[term] = rule
        }

        saveConfig()
        announce("Moved to \(destinationName)")
    }

    // MARK: - Voice Snippets

    func upsertSnippet(id: UUID? = nil, trigger: String, expansion: String) {
        let cleanedTrigger = trimmed(trigger)
        let cleanedExpansion = trimmed(expansion)
        guard !cleanedTrigger.isEmpty, !cleanedExpansion.isEmpty else { return }
        let normalizedTrigger = normalizedLookupKey(cleanedTrigger)

        if let id, let index = config.snippets.firstIndex(where: { $0.id == id }) {
            config.snippets[index].trigger = cleanedTrigger
            config.snippets[index].expansion = cleanedExpansion
            // Remove any other snippet with a case-colliding trigger so edits never create duplicates.
            config.snippets.removeAll { other in
                other.id != id && normalizedLookupKey(other.trigger) == normalizedTrigger
            }
            saveConfig()
            announce("Updated snippet")
        } else if let existingIndex = config.snippets.firstIndex(where: {
            normalizedLookupKey($0.trigger) == normalizedTrigger
        }) {
            let keptID = config.snippets[existingIndex].id
            config.snippets[existingIndex].trigger = cleanedTrigger
            config.snippets[existingIndex].expansion = cleanedExpansion
            config.snippets.removeAll { other in
                other.id != keptID && normalizedLookupKey(other.trigger) == normalizedTrigger
            }
            saveConfig()
            announce("Updated snippet")
        } else {
            config.snippets.append(DictationSnippet(trigger: cleanedTrigger, expansion: cleanedExpansion))
            saveConfig()
            announce("Added snippet")
        }
    }

    func deleteSnippet(id: UUID) {
        guard let removed = config.snippets.first(where: { $0.id == id }) else { return }
        config.snippets.removeAll { $0.id == id }
        saveConfig()
        let key = normalizedLookupKey(removed.trigger)
        registerUndo(actionName: "Delete Snippet", canRestore: { model in
            !model.config.snippets.contains {
                $0.id == removed.id || model.normalizedLookupKey($0.trigger) == key
            }
        }) { model in
            model.config.snippets.append(removed)
            model.saveConfig()
            model.announce("Restored snippet")
        }
        announce("Deleted snippet")
    }

    @discardableResult
    func createCustomDictionary(name: String, linkedStyles: [DictationStyle]) -> CustomDictionary {
        let cleanedName = trimmed(name)
        let finalName = cleanedName.isEmpty ? "Custom" : cleanedName
        let dictionary = CustomDictionary(
            name: finalName,
            entries: [:],
            linkedStyles: linkedStyles
        )
        config.customDictionaries.append(dictionary)
        saveConfig()
        triggerLightHaptic()
        announce("Created \(finalName)")
        return dictionary
    }

    func updateCustomDictionary(id: UUID, name: String, linkedStyles: [DictationStyle]) {
        guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
        let cleanedName = trimmed(name)
        if !cleanedName.isEmpty {
            config.customDictionaries[index].name = cleanedName
        }
        config.customDictionaries[index].linkedStyles = CustomDictionary.normalizedStyles(linkedStyles)
        saveConfig()
        triggerLightHaptic()
        announce("Updated \(config.customDictionaries[index].name)")
    }

    // MARK: - Dictionary & Snippet Template Sharing

    func makeTemplate(for selection: DictionarySelection) -> ClearDictTemplate? {
        switch selection {
        case .general:
            guard !config.vocabulary.isEmpty else { return nil }
            return ClearDictTemplate.dictionary(
                name: "General",
                linkedStyles: [],
                entries: config.vocabulary
            )
        case .custom(let id):
            guard let custom = customDictionary(for: id), !custom.entries.isEmpty else { return nil }
            return ClearDictTemplate.fromCustomDictionary(custom)
        }
    }

    func makeSnippetsTemplate() -> ClearDictTemplate? {
        guard !config.snippets.isEmpty else { return nil }
        return ClearDictTemplate.snippetsPack(snippets: config.snippets)
    }

    func importTemplate(fromFileURL url: URL, cleanInboxCopy: Bool = false) {
        let shouldCleanInboxCopy = cleanInboxCopy && Self.isInsideAppDocumentsInbox(url)
        defer {
            if shouldCleanInboxCopy {
                try? FileManager.default.removeItem(at: url)
            }
        }
        do {
            let template = try ClearDictTemplate.decode(fromFileURL: url)
            presentRootSheet(.importTemplate(template))
        } catch {
            presentImportError(error)
        }
    }

    @discardableResult
    func importDictionaryAsNew(
        from template: ClearDictTemplate,
        name: String,
        linkedStyles: [DictationStyle]
    ) -> CustomDictionary {
        let cleanedName = trimmed(name)
        let finalName = cleanedName.isEmpty ? template.name : cleanedName
        let dictionary = CustomDictionary(
            name: finalName,
            entries: template.entries,
            linkedStyles: linkedStyles
        )
        config.customDictionaries.append(dictionary)
        selectedDictionarySelection = .custom(dictionary.id)
        show(.dictionary)
        saveConfig()
        triggerLightHaptic()
        let count = dictionary.entries.count
        announce("Imported \(finalName) (\(count) \(count == 1 ? "term" : "terms"))")
        return dictionary
    }

    @discardableResult
    func mergeDictionary(
        from template: ClearDictTemplate,
        into destination: DictionarySelection,
        overwriteExisting: Bool
    ) -> ClearDictTemplate.MergeSummary {
        let summary: ClearDictTemplate.MergeSummary
        let destinationName: String

        switch destination {
        case .general:
            summary = template.vocabularyMergeSummary(
                into: config.vocabulary,
                overwriteExisting: overwriteExisting
            )
            config.vocabulary = template.mergedVocabulary(
                into: config.vocabulary,
                overwriteExisting: overwriteExisting
            )
            destinationName = "General"
            selectedDictionarySelection = .general

        case .custom(let id):
            guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else {
                return ClearDictTemplate.MergeSummary(addedCount: 0, updatedCount: 0, unchangedCount: template.entries.count)
            }
            summary = template.vocabularyMergeSummary(
                into: config.customDictionaries[index].entries,
                overwriteExisting: overwriteExisting
            )
            config.customDictionaries[index].entries = template.mergedVocabulary(
                into: config.customDictionaries[index].entries,
                overwriteExisting: overwriteExisting
            )
            destinationName = config.customDictionaries[index].name
            selectedDictionarySelection = .custom(id)
        }

        show(.dictionary)
        saveConfig()
        triggerLightHaptic()
        announce(Self.mergeAnnouncement(summary: summary, noun: "term", target: destinationName))
        return summary
    }

    @discardableResult
    func mergeSnippets(
        from template: ClearDictTemplate,
        overwriteExisting: Bool
    ) -> ClearDictTemplate.MergeSummary {
        let summary = template.snippetsMergeSummary(
            into: config.snippets,
            overwriteExisting: overwriteExisting
        )
        config.snippets = template.mergedSnippets(
            into: config.snippets,
            overwriteExisting: overwriteExisting
        )
        show(.snippets)
        saveConfig()
        triggerLightHaptic()
        announce(Self.mergeAnnouncement(summary: summary, noun: "snippet", target: "Snippets"))
        return summary
    }

    private static func mergeAnnouncement(
        summary: ClearDictTemplate.MergeSummary,
        noun: String,
        target: String
    ) -> String {
        var parts: [String] = []
        if summary.addedCount > 0 {
            parts.append("+\(summary.addedCount) \(summary.addedCount == 1 ? noun : "\(noun)s")")
        }
        if summary.updatedCount > 0 {
            parts.append("\(summary.updatedCount) updated")
        }
        if parts.isEmpty {
            return "\(target) already up to date"
        }
        return "Merged into \(target) (\(parts.joined(separator: ", ")))"
    }

    func deleteCustomDictionary(id: UUID) {
        guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
        let name = config.customDictionaries[index].name
        config.customDictionaries.remove(at: index)
        saveConfig()
        announce("Deleted \(name)")
    }

    // MARK: - History & Held Dictation

    func deleteHistoryItem(_ item: DictationHistoryItem) {
        settingsStore.deleteHistoryItem(id: item.id)
        history.removeAll { $0.id == item.id }
        let generation = historyGeneration
        registerUndo(actionName: "Delete Dictation", canRestore: {
            $0.historyGeneration == generation
        }) { model in
            model.settingsStore.restoreHistoryItem(item)
            model.refreshHistory()
            model.announce("Restored dictation")
        }
        announce("Deleted dictation")
    }

    func historyItem(for id: UUID) -> DictationHistoryItem? {
        history.first { $0.id == id }
    }

    func clearHistory() {
        settingsStore.clearHistory()
        history = []
        historyGeneration = UUID()
        discardObsoleteUndos()
        announce("History cleared")
    }

    func clearHeldDictation() {
        settingsStore.clearHeldDictation()
        heldDictation = nil
    }

    func clearScratchpad() {
        guard !playgroundText.isEmpty else { return }
        playgroundText = ""
        announce("Scratchpad cleared")
    }

    func copyToClipboard(_ text: String, announcement: String = "Copied") {
        UIPasteboard.general.string = text
        triggerLightHaptic()
        announce(announcement)
    }

    // MARK: - Helpers

    private func trimmed(_ string: String) -> String {
        string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedLookupKey(_ string: String) -> String {
        string.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    private func removeCaseCollidingKeys(
        matching normalizedKey: String,
        except keptKey: String,
        from dictionary: inout [String: String]
    ) {
        let colliding = dictionary.keys.filter {
            $0 != keptKey && normalizedLookupKey($0) == normalizedKey
        }
        for key in colliding {
            dictionary.removeValue(forKey: key)
        }
    }

    /// Queries iOS directly for whether the embedded keyboard extension has Allow Full Access enabled.
    /// Unlike `DictationSettingsStore.hasVerifiedKeyboardFullAccess()`, this reflects toggles made in
    /// iOS Settings immediately upon returning to the companion app (before the keyboard extension has
    /// been opened) and also updates back to `false` if Allow Full Access is later turned off, without
    /// reading system `UserDefaults` keys such as `AppleKeyboards`.
    static func detectKeyboardFullAccess() -> Bool {
        UIInputViewController().hasFullAccess
    }

    static func isInsideAppDocumentsInbox(_ url: URL) -> Bool {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return false
        }
        let inboxPath = documentsURL
            .appendingPathComponent("Inbox", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        let filePath = url.resolvingSymlinksInPath().standardizedFileURL.path
        return filePath.hasPrefix(inboxPath + "/")
    }
}
