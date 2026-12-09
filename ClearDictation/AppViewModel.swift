import AVFAudio
import ClearDictationKit
import Foundation
import Observation
import SwiftUI
import UIKit

enum AppRoute: String, Hashable {
    case dictation
    case dictionary
    case apiKeys
    case history
    case scratchpad
}

enum DictionarySelection: Hashable {
    case general
    case custom(UUID)
}

struct ModelPreset: Identifiable, Hashable {
    let id: String
    let modelID: String
    let provider: CleanupProvider

    init(modelID: String, provider: CleanupProvider) {
        self.id = "\(provider.rawValue)-\(modelID)"
        self.modelID = modelID
        self.provider = provider
    }

    static let all: [ModelPreset] = [
        ModelPreset(modelID: "gpt-6.2-sol", provider: .openAI),
        ModelPreset(modelID: "gpt-6.1-terra", provider: .openAI),
        ModelPreset(modelID: "gpt-6.1-sol", provider: .openAI),
        ModelPreset(modelID: "claude-haiku-5-5", provider: .anthropic),
        ModelPreset(modelID: "claude-sonnet-5-5", provider: .anthropic),
        ModelPreset(modelID: "gemini-4-hydrogen", provider: .gemini),
    ]

    static func presets(for provider: CleanupProvider) -> [ModelPreset] {
        all.filter { $0.provider == provider }
    }
}

@MainActor
@Observable
final class AppViewModel {
    private let settingsStore: DictationSettingsStore
    private let keychain: SharedKeychain
    private let pipeline: DictationPipeline
    @ObservationIgnored private var keySaveTask: Task<Void, Never>?
    @ObservationIgnored private var configSaveTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var keyCheckTask: Task<KeyCheckResult, Never>?
    @ObservationIgnored private var keyCheckGeneration: UInt64 = 0
    @ObservationIgnored private var lastPersistedConfig: DictationConfig

    var navigationPath: [AppRoute] = []
    var isOnboardingPresented = false
    var config: DictationConfig
    var keys: APIKeys
    private(set) var savedKeysSnapshot: APIKeys
    private(set) var history: [DictationHistoryItem]
    private(set) var heldDictation: HeldDictation?
    private(set) var micPermission: AVAudioApplication.recordPermission
    private(set) var isKeyboardEnabled: Bool
    private(set) var appleAvailability: AppleOnDeviceAvailability
    private(set) var pccAvailability: ApplePrivateCloudAvailability
    private(set) var keychainSaveError: String?
    private(set) var isTestingConnections = false
    private(set) var cleanupCheckResult: KeyCheckResult?
    private(set) var toastMessage: String?

    var playgroundText: String = ""

    init(
        settingsStore: DictationSettingsStore = .shared,
        keychain: SharedKeychain = .shared,
        pipeline: DictationPipeline = DictationPipeline()
    ) {
        self.settingsStore = settingsStore
        self.keychain = keychain
        self.pipeline = pipeline
        let loadedConfig = settingsStore.loadConfig()
        let loadedKeys = keychain.loadKeys()
        self.config = loadedConfig
        self.lastPersistedConfig = loadedConfig
        self.keys = loadedKeys
        self.savedKeysSnapshot = loadedKeys
        self.history = settingsStore.loadHistory()
        self.heldDictation = settingsStore.loadHeldDictation()
        self.micPermission = AVAudioApplication.shared.recordPermission
        self.isKeyboardEnabled = Self.detectKeyboardEnabled()
        self.appleAvailability = AppleOnDeviceCleaner.availability()
        self.pccAvailability = ApplePrivateCloudCleaner.availability()
    }

    // MARK: - Derived Status & Stats

    var isMicGranted: Bool {
        micPermission == .granted
    }

    var isMicDenied: Bool {
        micPermission == .denied
    }

    var areKeysConfigured: Bool {
        sanitizedKeys(keys).isReady(for: config)
    }

    /// True when the active cleanup provider is both configured (if BYOK) and available on this device.
    var isCleanupReady: Bool {
        switch config.provider {
        case .applePrivateCloud:
            pccAvailability.isAvailable
        case .appleIntelligence:
            appleAvailability.isAvailable
        case .openAI, .anthropic, .gemini:
            areKeysConfigured
        }
    }

    var activeModelDisplay: String {
        if config.provider == .applePrivateCloud {
            return "Apple Private Cloud"
        }
        if config.provider == .appleIntelligence {
            return "Apple On-Device"
        }
        let configured = trimmed(config.model)
        return configured.isEmpty ? config.provider.defaultModel : configured
    }

    var activeStyleDisplay: String {
        config.style.displayName
    }

    var completedSetupSteps: Int {
        (isMicGranted ? 1 : 0) + (isCleanupReady ? 1 : 0) + (isKeyboardEnabled ? 1 : 0)
    }

    var isSetupComplete: Bool {
        completedSetupSteps == 3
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

    func customDictionary(for id: UUID) -> CustomDictionary? {
        config.customDictionaries.first { $0.id == id }
    }

    func isKeySaved(_ value: String, comparedTo savedValue: String) -> Bool {
        let cleaned = trimmed(value)
        return !cleaned.isEmpty && cleaned == trimmed(savedValue) && keychainSaveError == nil
    }

    // MARK: - Toast Feedback

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        AccessibilityNotification.Announcement(message).post()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.0))
            guard let self, !Task.isCancelled else { return }
            self.toastMessage = nil
        }
    }

    // MARK: - Live Refresh & Deep Links

    func refreshLiveState() {
        let latestMic = AVAudioApplication.shared.recordPermission
        if micPermission != latestMic {
            micPermission = latestMic
        }
        let latestKB = Self.detectKeyboardEnabled()
        if isKeyboardEnabled != latestKB {
            isKeyboardEnabled = latestKB
        }
        let latestApple = AppleOnDeviceCleaner.availability()
        if appleAvailability != latestApple {
            appleAvailability = latestApple
        }
        let latestPCC = ApplePrivateCloudCleaner.availability()
        if pccAvailability != latestPCC {
            pccAvailability = latestPCC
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

    func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "cleardictation" else { return }
        let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTarget: String
        if let host, !host.isEmpty {
            rawTarget = host
        } else {
            rawTarget = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        let target = rawTarget.lowercased()
        switch target {
        case "settings", "keys":
            isOnboardingPresented = false
            navigationPath = [.apiKeys]
        case "setup", "onboarding":
            isOnboardingPresented = true
        case "dictionary", "vocab", "vocabulary":
            isOnboardingPresented = false
            navigationPath = [.dictionary]
        case "style", "prompt", "dictation":
            isOnboardingPresented = false
            navigationPath = [.dictation]
        case "history", "privacy":
            isOnboardingPresented = false
            navigationPath = [.history]
        case "scratchpad", "playground":
            isOnboardingPresented = false
            navigationPath = [.scratchpad]
        default:
            isOnboardingPresented = false
            navigationPath = []
        }
    }

    // MARK: - Permissions

    func requestMicrophonePermission() async {
        _ = await AVAudioApplication.requestRecordPermission()
        micPermission = AVAudioApplication.shared.recordPermission
    }

    // MARK: - Persistence

    func saveConfig() {
        configSaveTask?.cancel()
        configSaveTask = nil
        guard config != lastPersistedConfig else { return }
        lastPersistedConfig = config
        settingsStore.saveConfig(config)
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

    func saveKeys() {
        keySaveTask?.cancel()
        keySaveTask = nil
        let cleaned = sanitizedKeys(keys)
        do {
            try keychain.saveKeys(cleaned)
            savedKeysSnapshot = cleaned
            keychainSaveError = nil
        } catch {
            keychainSaveError = error.localizedDescription
        }
    }

    func scheduleSaveKeys() {
        cancelConnectionTest()
        cleanupCheckResult = nil
        keySaveTask?.cancel()
        keySaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            self.saveKeys()
        }
    }

    func flushPendingKeySave() {
        guard keySaveTask != nil else { return }
        saveKeys()
    }

    func cancelConnectionTest() {
        keyCheckGeneration &+= 1
        keyCheckTask?.cancel()
        keyCheckTask = nil
        if isTestingConnections {
            isTestingConnections = false
        }
    }

    func testConnections() async {
        guard !isTestingConnections else { return }
        saveKeys()
        keyCheckGeneration &+= 1
        let gen = keyCheckGeneration
        isTestingConnections = true
        cleanupCheckResult = nil

        let activeProvider = config.provider
        let testedKey = sanitizedKeys(keys).cleanupKey(for: activeProvider)
        let pipeline = self.pipeline

        let task = Task {
            await pipeline.verifyCleanupKey(provider: activeProvider, apiKey: testedKey)
        }
        keyCheckTask = task
        let cleanupResult = await task.value

        guard !Task.isCancelled,
              keyCheckGeneration == gen,
              config.provider == activeProvider,
              sanitizedKeys(keys).cleanupKey(for: activeProvider) == testedKey else {
            return
        }

        keyCheckTask = nil
        cleanupCheckResult = cleanupResult
        if cleanupResult.isValid {
            showToast("\(activeProvider.displayName) key verified")
        }
        isTestingConnections = false
    }

    func selectTranscriptionEngine(_ engine: TranscriptionEngine) {
        guard config.transcriptionEngine != engine else { return }
        config.transcriptionEngine = engine
        saveConfig()
        triggerLightHaptic()
        showToast("Speech: \(engine.shortName)")
    }

    func selectProvider(_ newProvider: CleanupProvider) {
        guard config.provider != newProvider else { return }
        cancelConnectionTest()
        config.provider = newProvider
        cleanupCheckResult = nil
        let currentModel = trimmed(config.model)
        let matchesNewProviderPreset = ModelPreset.presets(for: newProvider).contains {
            $0.modelID == currentModel
        }
        if !matchesNewProviderPreset {
            config.model = newProvider.defaultModel
        }
        saveConfig()
    }

    func applyPreset(_ preset: ModelPreset) {
        if config.provider != preset.provider {
            cancelConnectionTest()
            cleanupCheckResult = nil
        }
        config.provider = preset.provider
        config.model = preset.modelID
        saveConfig()
    }

    func selectStyle(_ style: DictationStyle) {
        guard config.style != style else { return }
        config.style = style
        saveConfig()
        triggerLightHaptic()
        showToast("Style: \(style.displayName)")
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
        showToast("Custom instructions cleared")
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

        switch selection {
        case .general:
            if let originalTerm, originalTerm != cleanedTerm {
                config.vocabulary.removeValue(forKey: originalTerm)
            }
            config.vocabulary[cleanedTerm] = cleanedRule
        case .custom(let id):
            guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
            if let originalTerm, originalTerm != cleanedTerm {
                config.customDictionaries[index].entries.removeValue(forKey: originalTerm)
            }
            config.customDictionaries[index].entries[cleanedTerm] = cleanedRule
        }

        saveConfig()
        showToast(originalTerm == nil ? "Added to dictionary" : "Updated dictionary term")
    }

    func deleteVocabularyTerm(_ term: String, in selection: DictionarySelection = .general) {
        switch selection {
        case .general:
            config.vocabulary.removeValue(forKey: term)
        case .custom(let id):
            guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
            config.customDictionaries[index].entries.removeValue(forKey: term)
        }
        saveConfig()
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

        if let destIdx = destinationIndex {
            config.customDictionaries[destIdx].entries[term] = rule
        } else {
            config.vocabulary[term] = rule
        }

        saveConfig()
        showToast("Moved to \(destinationName)")
    }

    func clearVocabulary(in selection: DictionarySelection = .general) {
        switch selection {
        case .general:
            config.vocabulary = [:]
            saveConfig()
            showToast("General dictionary cleared")
        case .custom(let id):
            guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
            let name = config.customDictionaries[index].name
            config.customDictionaries[index].entries = [:]
            saveConfig()
            showToast("Cleared \(name) terms")
        }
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
        showToast("Created \(finalName)")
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
        showToast("Updated \(config.customDictionaries[index].name)")
    }

    func deleteCustomDictionary(id: UUID) {
        guard let index = config.customDictionaries.firstIndex(where: { $0.id == id }) else { return }
        let name = config.customDictionaries[index].name
        config.customDictionaries.remove(at: index)
        saveConfig()
        showToast("Deleted \(name)")
    }

    // MARK: - History & Held Dictation

    func deleteHistoryItem(_ item: DictationHistoryItem) {
        settingsStore.deleteHistoryItem(id: item.id)
        history.removeAll { $0.id == item.id }
    }

    func clearHistory() {
        settingsStore.clearHistory()
        history = []
        showToast("History cleared")
    }

    func clearHeldDictation() {
        settingsStore.clearHeldDictation()
        heldDictation = nil
    }

    func copyToClipboard(_ text: String, toast: String = "Copied to clipboard") {
        UIPasteboard.general.string = text
        showToast(toast)
    }

    // MARK: - Helpers

    private func trimmed(_ string: String) -> String {
        string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sanitizedKeys(_ raw: APIKeys) -> APIKeys {
        APIKeys(
            openAI: trimmed(raw.openAI),
            anthropic: trimmed(raw.anthropic),
            gemini: trimmed(raw.gemini)
        )
    }

    private static func detectKeyboardEnabled() -> Bool {
        guard let keyboards = UserDefaults.standard.array(forKey: "AppleKeyboards") as? [String] else {
            return false
        }
        return keyboards.contains { $0.hasPrefix("wehbellc.ClearDictation.Keyboard") }
    }
}
