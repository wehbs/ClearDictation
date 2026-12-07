import AVFAudio
import ClearDictationKit
import Foundation
import Observation
import UIKit

enum AppTab: Hashable {
    case home
    case dictionary
    case style
    case scratchpad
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

struct DictationStylePreset: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let exampleText: String
    let prompt: String

    static let all: [DictationStylePreset] = [
        DictationStylePreset(
            id: "default",
            title: "Natural Clean",
            subtitle: "Self-corrections, filler removal & clean punctuation",
            exampleText: "Tell Sophie I'm leaving in 5 minutes and picking up coffee on the way.",
            prompt: ClearDictationConstants.defaultSystemPrompt
        ),
        DictationStylePreset(
            id: "concise",
            title: "Concise Chat",
            subtitle: "Tight, conversational phrasing for Messages & Slack",
            exampleText: "Leaving in 5, grabbing coffee on the way",
            prompt: ClearDictationConstants.defaultSystemPrompt
                + "\nADDITIONAL STYLE:\nKeep phrasing tight and conversational for chat apps (Messages, Slack, WhatsApp). Preserve the speaker's exact intent while trimming rambling phrasing and avoiding overly stiff punctuation."
        ),
        DictationStylePreset(
            id: "formal",
            title: "Polished Email",
            subtitle: "Clear structure, grammar & professional tone",
            exampleText: "Hi team, I'll send over the updated deck by 3:00 PM today. Let me know if you have any feedback.",
            prompt: ClearDictationConstants.defaultSystemPrompt
                + "\nADDITIONAL STYLE:\nUse clear paragraph breaks, crisp grammar, and polished punctuation suited for professional email or notes while keeping the speaker's natural voice."
        ),
        DictationStylePreset(
            id: "casual",
            title: "very casual",
            subtitle: "lowercase, relaxed punctuation",
            exampleText: "hey are you free for lunch tomorrow? let's do 12 if that works for you",
            prompt: ClearDictationConstants.defaultSystemPrompt
                + "\nADDITIONAL STYLE:\nWrite in a very casual texting style: use lowercase at the start of sentences unless it is a proper noun or 'I', keep question marks, and omit trailing periods."
        ),
    ]
}

@MainActor
@Observable
final class AppViewModel {
    private let settingsStore: DictationSettingsStore
    private let keychain: SharedKeychain
    private let pipeline: DictationPipeline
    private var keySaveTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    var selectedTab: AppTab = .home
    var isSettingsPresented = false
    var isOnboardingPresented = false
    var config: DictationConfig
    var keys: APIKeys
    private(set) var savedKeysSnapshot: APIKeys
    private(set) var history: [DictationHistoryItem]
    private(set) var heldDictation: HeldDictation?
    private(set) var micPermission: AVAudioApplication.recordPermission
    private(set) var isKeyboardEnabled: Bool
    private(set) var keychainSaveError: String?
    private(set) var isTestingConnections = false
    private(set) var groqCheckResult: KeyCheckResult?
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
        self.keys = loadedKeys
        self.savedKeysSnapshot = loadedKeys
        self.history = settingsStore.loadHistory()
        self.heldDictation = settingsStore.loadHeldDictation()
        self.micPermission = AVAudioApplication.shared.recordPermission
        self.isKeyboardEnabled = Self.detectKeyboardEnabled()
    }

    // MARK: - Derived Status & Stats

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

    var totalWordsDictated: Int {
        history.reduce(0) { partial, item in
            partial + item.cleanedText.split(whereSeparator: \.isWhitespace).count
        }
    }

    var averageLatencySeconds: Double? {
        guard !history.isEmpty else { return nil }
        let totalMs = history.reduce(0) { $0 + $1.transcriptionMs + $1.cleanupMs }
        return Double(totalMs) / Double(history.count) / 1000.0
    }

    var activeStylePreset: DictationStylePreset? {
        DictationStylePreset.all.first { $0.prompt == config.systemPrompt }
    }

    var activeStyleLabel: String {
        activeStylePreset?.title ?? "Custom"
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

    // MARK: - Toast Feedback

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.0))
            guard let self, !Task.isCancelled else { return }
            self.toastMessage = nil
        }
    }

    // MARK: - Live Refresh & Deep Links

    func refreshLiveState() {
        micPermission = AVAudioApplication.shared.recordPermission
        isKeyboardEnabled = Self.detectKeyboardEnabled()
        refreshHistory()
    }

    func refreshHistory() {
        history = settingsStore.loadHistory()
        heldDictation = settingsStore.loadHeldDictation()
    }

    func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "cleardictation" else { return }
        let target = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
        switch target {
        case "settings", "keys":
            isOnboardingPresented = false
            isSettingsPresented = true
        case "setup", "onboarding":
            isSettingsPresented = false
            isOnboardingPresented = true
        case "dictionary", "vocab", "vocabulary":
            isSettingsPresented = false
            selectedTab = .dictionary
        case "style", "prompt":
            isSettingsPresented = false
            selectedTab = .style
        case "scratchpad", "playground":
            isSettingsPresented = false
            selectedTab = .scratchpad
        default:
            isSettingsPresented = false
            selectedTab = .home
        }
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
        groqCheckResult = nil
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

    func testConnections() async {
        saveKeys()
        isTestingConnections = true
        groqCheckResult = nil
        cleanupCheckResult = nil

        let currentKeys = sanitizedKeys(keys)
        let activeProvider = config.provider
        let pipeline = self.pipeline

        async let groqTask = pipeline.verifyGroqKey(currentKeys.groq)
        async let cleanupTask = pipeline.verifyCleanupKey(
            provider: activeProvider,
            apiKey: currentKeys.cleanupKey(for: activeProvider)
        )

        let (groqResult, cleanupResult) = await (groqTask, cleanupTask)
        groqCheckResult = groqResult
        cleanupCheckResult = cleanupResult
        isTestingConnections = false

        if groqResult.isValid && cleanupResult.isValid {
            showToast("API keys verified")
        }
    }

    func selectProvider(_ newProvider: CleanupProvider) {
        guard config.provider != newProvider else { return }
        config.provider = newProvider
        cleanupCheckResult = nil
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
        if config.provider != preset.provider {
            cleanupCheckResult = nil
        }
        config.provider = preset.provider
        config.model = preset.modelID
        saveConfig()
    }

    func applyStylePreset(_ preset: DictationStylePreset) {
        config.systemPrompt = preset.prompt
        saveConfig()
        showToast("Style set to \(preset.title)")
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
        showToast(originalTerm == nil ? "Added to dictionary" : "Updated dictionary term")
    }

    func deleteVocabularyTerm(_ term: String) {
        config.vocabulary.removeValue(forKey: term)
        saveConfig()
    }

    func resetVocabularyToDefaults() {
        config.vocabulary = ClearDictationConstants.defaultVocabulary
        saveConfig()
        showToast("Dictionary reset")
    }

    func resetSystemPromptToDefault() {
        config.systemPrompt = ClearDictationConstants.defaultSystemPrompt
        saveConfig()
        showToast("Prompt reset to default")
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
