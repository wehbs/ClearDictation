import AVFAudio
import ClearDictationKit
import Foundation
import Observation
import UIKit

enum AppTab: Hashable {
    case setup
    case settings
    case promptAndVocab
    case history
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
        ModelPreset(modelID: "gpt-6.1-sol", provider: .openAI),
        ModelPreset(modelID: "gpt-6.2-sol", provider: .openAI),
        ModelPreset(modelID: "claude-sonnet-5-5", provider: .anthropic),
        ModelPreset(modelID: "gemini-2.5-flash", provider: .gemini),
    ]
}

@MainActor
@Observable
final class AppViewModel {
    private let settingsStore: DictationSettingsStore
    private let keychain: SharedKeychain

    var config: DictationConfig
    var keys: APIKeys
    private(set) var savedKeysSnapshot: APIKeys
    private(set) var history: [DictationHistoryItem]
    private(set) var heldDictation: HeldDictation?
    private(set) var micPermission: AVAudioApplication.recordPermission
    private(set) var isKeyboardEnabled: Bool
    private(set) var keychainSaveError: String?

    var playgroundText: String = ""

    init(
        settingsStore: DictationSettingsStore = .shared,
        keychain: SharedKeychain = .shared
    ) {
        self.settingsStore = settingsStore
        self.keychain = keychain
        let loadedConfig = settingsStore.loadConfig()
        let loadedKeys = keychain.loadKeys()
        self.config = loadedConfig
        self.keys = loadedKeys
        self.savedKeysSnapshot = loadedKeys
        self.history = settingsStore.loadHistory()
        self.heldDictation = settingsStore.loadHeldDictation()
        self.micPermission = AVAudioApplication.shared.recordPermission
        self.isKeyboardEnabled = Self.detectKeyboardEnabled()
    }

    // MARK: - Derived Status

    var isMicGranted: Bool {
        micPermission == .granted
    }

    var isMicDenied: Bool {
        micPermission == .denied
    }

    var hasGroqKey: Bool {
        !trimmed(keys.groq).isEmpty
    }

    var hasActiveCleanupKey: Bool {
        !trimmed(keys.cleanupKey(for: config.provider)).isEmpty
    }

    var areKeysConfigured: Bool {
        sanitizedKeys(keys).isReady(for: config.provider)
    }

    var completedSetupSteps: Int {
        (isMicGranted ? 1 : 0) + (areKeysConfigured ? 1 : 0) + (isKeyboardEnabled ? 1 : 0)
    }

    var isSetupComplete: Bool {
        completedSetupSteps == 3
    }

    var sortedVocabularyEntries: [(term: String, rule: String)] {
        config.vocabulary
            .map { (term: $0.key, rule: $0.value) }
            .sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
    }

    func isKeySaved(_ value: String, comparedTo savedValue: String) -> Bool {
        let cleaned = trimmed(value)
        return !cleaned.isEmpty && cleaned == trimmed(savedValue) && keychainSaveError == nil
    }

    // MARK: - Live Refresh

    func refreshLiveState() {
        micPermission = AVAudioApplication.shared.recordPermission
        isKeyboardEnabled = Self.detectKeyboardEnabled()
        refreshHistory()
    }

    func refreshHistory() {
        history = settingsStore.loadHistory()
        heldDictation = settingsStore.loadHeldDictation()
    }

    // MARK: - Permissions

    func requestMicrophonePermission() async {
        _ = await AVAudioApplication.requestRecordPermission()
        micPermission = AVAudioApplication.shared.recordPermission
    }

    // MARK: - Persistence

    func saveConfig() {
        settingsStore.saveConfig(config)
    }

    func saveKeys() {
        let cleaned = sanitizedKeys(keys)
        do {
            try keychain.saveKeys(cleaned)
            savedKeysSnapshot = cleaned
            keychainSaveError = nil
        } catch {
            keychainSaveError = error.localizedDescription
        }
    }

    func selectProvider(_ newProvider: CleanupProvider) {
        guard config.provider != newProvider else { return }
        config.provider = newProvider
        let currentModel = trimmed(config.model)
        let matchesAnotherProviderPreset = ModelPreset.all.contains {
            $0.modelID == currentModel && $0.provider != newProvider
        }
        let matchesAnotherProviderDefault = CleanupProvider.allCases.contains {
            $0 != newProvider && $0.defaultModel == currentModel
        }
        if currentModel.isEmpty || matchesAnotherProviderPreset || matchesAnotherProviderDefault {
            config.model = newProvider.defaultModel
        }
        saveConfig()
    }

    func applyPreset(_ preset: ModelPreset) {
        config.provider = preset.provider
        config.model = preset.modelID
        saveConfig()
    }

    // MARK: - Vocabulary & Prompt

    func upsertVocabularyTerm(originalTerm: String? = nil, term: String, rule: String) {
        let cleanedTerm = trimmed(term)
        guard !cleanedTerm.isEmpty else { return }
        let cleanedRule = trimmed(rule)
        if let originalTerm, originalTerm != cleanedTerm {
            config.vocabulary.removeValue(forKey: originalTerm)
        }
        config.vocabulary[cleanedTerm] = cleanedRule
        saveConfig()
    }

    func deleteVocabularyTerm(_ term: String) {
        config.vocabulary.removeValue(forKey: term)
        saveConfig()
    }

    func resetVocabularyToDefaults() {
        config.vocabulary = ClearDictationConstants.defaultVocabulary
        saveConfig()
    }

    func resetSystemPromptToDefault() {
        config.systemPrompt = ClearDictationConstants.defaultSystemPrompt
        saveConfig()
    }

    // MARK: - History & Held Dictation

    func clearHistory() {
        settingsStore.clearHistory()
        history = []
    }

    func clearHeldDictation() {
        settingsStore.clearHeldDictation()
        heldDictation = nil
    }

    func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text
    }

    // MARK: - Helpers

    private func trimmed(_ string: String) -> String {
        string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sanitizedKeys(_ raw: APIKeys) -> APIKeys {
        APIKeys(
            groq: trimmed(raw.groq),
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
