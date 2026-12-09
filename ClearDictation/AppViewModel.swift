import AVFAudio
import ClearDictationKit
import Foundation
import Observation
import UIKit

enum AppRoute: String, Hashable, CaseIterable, Identifiable {
    case dictation
    case dictionary
    case apiKeys
    case history
    case scratchpad

    var id: String { rawValue }
}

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
    private var keySaveTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    var selectedTab: AppTab = .home
    var navigationPath: [AppRoute] = []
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
        var loadedConfig = settingsStore.loadConfig()
        // Keep the core engine prompt app-managed so protocol tags & safety rules stay intact.
        if loadedConfig.systemPrompt != ClearDictationConstants.defaultSystemPrompt {
            loadedConfig.systemPrompt = ClearDictationConstants.defaultSystemPrompt
            settingsStore.saveConfig(loadedConfig)
        }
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

    var hasOpenAIKey: Bool {
        !trimmed(keys.openAI).isEmpty
    }

    var hasGeminiKey: Bool {
        !trimmed(keys.gemini).isEmpty
    }

    var hasActiveCleanupKey: Bool {
        !trimmed(keys.cleanupKey(for: config.provider)).isEmpty
    }

    var areKeysConfigured: Bool {
        sanitizedKeys(keys).isReady(for: config)
    }

    var activeModelDisplay: String {
        switch config.transcriptionEngine {
        case .geminiTranscribe:
            return "gemini-3.5-transcribe"
        case .geminiNativeAudio:
            let trimmedModel = trimmed(config.model)
            return trimmedModel.lowercased().hasPrefix("gemini") && trimmedModel != "gemini-3.5-transcribe"
                ? trimmedModel
                : CleanupProvider.gemini.defaultModel
        case .groqWhisper, .openAITranscribe, .appleSpeech, .cohereNano:
            return config.model
        }
    }

    var activeStyleDisplay: String {
        config.transcriptionEngine.supportsStylePresets ? config.style.displayName : "Smart 1-Hop"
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

    var averageLatencyMs: Int? {
        guard !history.isEmpty else { return nil }
        let totalMs = history.reduce(0) { $0 + $1.transcriptionMs + $1.cleanupMs }
        return totalMs / history.count
    }

    var averageLatencySeconds: Double? {
        guard let ms = averageLatencyMs else { return nil }
        return Double(ms) / 1000.0
    }

    var activeStyleLabel: String {
        config.style.displayName
    }

    var hasCustomInstructions: Bool {
        !trimmed(config.customInstructions).isEmpty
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
        let activeEngine = config.transcriptionEngine
        let activeProvider = config.provider
        let pipeline = self.pipeline

        switch activeEngine {
        case .groqWhisper:
            async let groqTask = pipeline.verifyGroqKey(currentKeys.groq)
            async let cleanupTask = pipeline.verifyCleanupKey(
                provider: activeProvider,
                apiKey: currentKeys.cleanupKey(for: activeProvider)
            )
            let (groqResult, cleanupResult) = await (groqTask, cleanupTask)
            groqCheckResult = groqResult
            cleanupCheckResult = cleanupResult
            if groqResult.isValid && cleanupResult.isValid {
                showToast("API keys verified")
            }

        case .openAITranscribe:
            if activeProvider == .openAI {
                let openAIResult = await pipeline.verifyCleanupKey(provider: .openAI, apiKey: currentKeys.openAI)
                cleanupCheckResult = openAIResult
                if openAIResult.isValid {
                    showToast("OpenAI key verified")
                }
            } else {
                async let sttTask = pipeline.verifyCleanupKey(provider: .openAI, apiKey: currentKeys.openAI)
                async let cleanupTask = pipeline.verifyCleanupKey(
                    provider: activeProvider,
                    apiKey: currentKeys.cleanupKey(for: activeProvider)
                )
                let (sttResult, cleanupResult) = await (sttTask, cleanupTask)
                groqCheckResult = sttResult
                cleanupCheckResult = cleanupResult
                if sttResult.isValid && cleanupResult.isValid {
                    showToast("API keys verified")
                }
            }

        case .appleSpeech, .cohereNano:
            let cleanupResult = await pipeline.verifyCleanupKey(
                provider: activeProvider,
                apiKey: currentKeys.cleanupKey(for: activeProvider)
            )
            cleanupCheckResult = cleanupResult
            if cleanupResult.isValid {
                showToast("\(activeProvider.displayName) key verified")
            }

        case .geminiTranscribe, .geminiNativeAudio:
            let geminiResult = await pipeline.verifyCleanupKey(provider: .gemini, apiKey: currentKeys.gemini)
            cleanupCheckResult = geminiResult
            if geminiResult.isValid {
                showToast("Gemini key verified")
            }
        }

        isTestingConnections = false
    }

    func selectTranscriptionEngine(_ engine: TranscriptionEngine) {
        guard config.transcriptionEngine != engine else { return }
        config.transcriptionEngine = engine
        groqCheckResult = nil
        cleanupCheckResult = nil

        switch engine {
        case .geminiTranscribe:
            config.provider = .gemini
            config.model = "gemini-3.5-transcribe"
        case .geminiNativeAudio:
            config.provider = .gemini
            if !trimmed(config.model).lowercased().hasPrefix("gemini") || config.model == "gemini-3.5-transcribe" {
                config.model = CleanupProvider.gemini.defaultModel
            }
        case .openAITranscribe:
            if config.provider != .openAI || config.model == "gemini-3.5-transcribe" {
                config.provider = .openAI
                config.model = CleanupProvider.openAI.defaultModel
            }
        case .groqWhisper, .appleSpeech, .cohereNano:
            if config.model == "gemini-3.5-transcribe" {
                config.provider = .openAI
                config.model = CleanupProvider.openAI.defaultModel
            }
        }

        saveConfig()
        triggerLightHaptic()
        showToast("Engine: \(engine.shortBadge)")
    }

    func selectProvider(_ newProvider: CleanupProvider) {
        guard config.provider != newProvider else { return }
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
            cleanupCheckResult = nil
        }
        config.provider = preset.provider
        config.model = preset.modelID
        saveConfig()
    }

    func selectStyle(_ style: DictationStyle) {
        guard config.style != style else { return }
        config.style = style
        config.systemPrompt = ClearDictationConstants.defaultSystemPrompt
        saveConfig()
        triggerLightHaptic()
        showToast("Style: \(style.displayName)")
    }

    func selectColorway(_ colorway: HardwareColorway) {
        guard config.colorway != colorway else { return }
        config.colorway = colorway
        saveConfig()
        triggerLightHaptic()
        showToast("Colorway: \(colorway.displayName)")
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
