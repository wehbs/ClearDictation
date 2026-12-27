import Foundation

public enum CleanupProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case applePrivateCloud
    case localCleanup
    case appleIntelligence
    case chatGPT
    case openAIFast
    case off

    public var id: String { rawValue }

    /// Cleanup providers that perform AI rewriting (excludes `.off`).
    public static let activeProviders: [CleanupProvider] = [
        .applePrivateCloud,
        .localCleanup,
        .appleIntelligence,
        .chatGPT,
        .openAIFast,
    ]

    public var isOpenAI: Bool { self == .chatGPT || requiresOpenAIAPIKey }

    public var supportsOfflineFallback: Bool {
        self == .applePrivateCloud || self == .chatGPT || self == .openAIFast
    }

    public var requiresOpenAIAPIKey: Bool {
        self == .openAIFast
    }

    /// True when this provider (or speech-only `.off`) supports automatic multi-language (`Auto`) mode.
    /// Clear Local (`LFM3-1.7B`) is English-only, so `Auto` is hidden while Clear Local is active.
    public var supportsAutoLanguage: Bool {
        self != .localCleanup
    }

    /// True when this cleanup provider actively rewrites dictations in `language`.
    public func supportsCleanup(for language: DictationLanguage) -> Bool {
        switch self {
        case .off:
            false
        case .localCleanup:
            language == .english
        case .applePrivateCloud, .appleIntelligence, .chatGPT, .openAIFast:
            true
        }
    }

    public var displayName: String {
        switch self {
        case .applePrivateCloud: "Apple Private Cloud"
        case .localCleanup: "Clear Cleanup"
        case .appleIntelligence: "Apple On-Device"
        case .chatGPT: "ChatGPT"
        case .openAIFast: "OpenAI Fast"
        case .off: "Off"
        }
    }

    public var subtitle: String {
        switch self {
        case .applePrivateCloud:
            "Private cloud cleanup by Apple"
        case .localCleanup:
            "Offline English cleanup"
        case .appleIntelligence:
            "Offline with Apple Intelligence"
        case .chatGPT:
            "Uses your ChatGPT plan"
        case .openAIFast:
            "Uses your OpenAI API key"
        case .off:
            "Speech only"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        if raw == "openAIAudio" {
            self = .openAIFast
        } else {
            self = CleanupProvider(rawValue: raw) ?? .applePrivateCloud
        }
    }
}

public enum TranscriptionEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    case cohereNano
    case appleSpeech

    public var id: String { rawValue }

    public var shortName: String {
        switch self {
        case .cohereNano: "Clear Speech"
        case .appleSpeech: "Apple Speech"
        }
    }

    public var subtitle: String {
        switch self {
        case .cohereNano: "Downloadable speech model"
        case .appleSpeech: "Built-in speech recognition"
        }
    }

    /// True when this speech engine natively supports automatic multi-language (`Auto`) mode.
    /// Apple Speech (`SpeechTranscriber`) binds to a single locale per session and does not support
    /// automatic language detection or Spanglish code-switching.
    public var supportsAutoLanguage: Bool {
        self == .cohereNano
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = TranscriptionEngine(rawValue: raw) ?? .cohereNano
    }
}

public enum DictationLanguage: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto = "auto"
    case english = "en"
    case spanish = "es"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: "Auto"
        case .english: "English"
        case .spanish: "Spanish"
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: "Auto"
        case .english: "EN"
        case .spanish: "ES"
        }
    }

    public static func resolved(from code: String) -> DictationLanguage {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "auto" {
            return .auto
        }
        if normalized == "es" || normalized.hasPrefix("es-") || normalized.hasPrefix("es_") {
            return .spanish
        }
        return .english
    }
}

public enum DictationStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    // Raw values are shared by saved settings and exported .cleardict files.
    case naturalClean
    case conciseChat
    case polishedEmail
    case veryCasual

    public var id: String { rawValue }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        // Keep the former Work selection and its dictionary links together.
        if raw == "work" {
            self = .polishedEmail
        } else if let style = Self(rawValue: raw) {
            self = style
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown dictation style")
        }
    }

    public var displayName: String {
        switch self {
        case .naturalClean: "Natural"
        case .conciseChat: "Concise"
        case .polishedEmail: "Polished"
        case .veryCasual: "very casual"
        }
    }

    public var subtitle: String {
        switch self {
        case .naturalClean: "Light cleanup, your voice"
        case .conciseChat: "Shorter, less repetition"
        case .polishedEmail: "Professional, refined tone"
        case .veryCasual: "lowercase, texting style"
        }
    }

    public var instruction: String? {
        switch self {
        case .naturalClean:
            nil
        case .conciseChat:
            "Tighten the message into noticeably fewer words: cut wordy phrases, redundant qualifiers, and repetition while keeping sentences crisp and direct. Keep all questions, facts, and final corrected values. Preserve the exact language(s) spoken (including mixed-language speech) and tone."
        case .polishedEmail:
            "Improve grammar, punctuation, and paragraph structure for a professional tone while keeping the speaker's voice, details, and acronyms intact. Preserve the exact language(s) spoken (including mixed-language speech) without translating."
        case .veryCasual:
            "Write in a very casual texting style: write every letter in lowercase (including sentence starts, 'i', proper nouns, and acronyms), keep question marks, and omit trailing periods. Preserve the exact language(s) spoken (including mixed-language speech)."
        }
    }
}

public struct CustomDictionary: Codable, Identifiable, Equatable, Sendable {
    public static let defaultWorkID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    public static let defaultWork = CustomDictionary(
        id: defaultWorkID,
        name: "Work",
        entries: [:],
        linkedStyles: [.polishedEmail]
    )

    public let id: UUID
    public var name: String
    public var entries: [String: String]
    public var linkedStyles: [DictationStyle] {
        didSet {
            let normalized = Self.normalizedStyles(linkedStyles)
            if linkedStyles != normalized {
                linkedStyles = normalized
            }
        }
    }

    public init(
        id: UUID = UUID(),
        name: String,
        entries: [String: String] = [:],
        linkedStyles: [DictationStyle] = []
    ) {
        self.id = id
        self.name = name
        self.entries = entries
        self.linkedStyles = Self.normalizedStyles(linkedStyles)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "Untitled"
        self.entries = (try? container.decodeIfPresent([String: String].self, forKey: .entries)) ?? [:]
        let styles = try? container.decodeIfPresent(LossyCodableArray<DictationStyle>.self, forKey: .linkedStyles)
        self.linkedStyles = Self.normalizedStyles(styles?.elements ?? [])
    }

    public var linkedStylesSummary: String {
        let normalized = Self.normalizedStyles(linkedStyles)
        guard !normalized.isEmpty else { return "Not linked to any style" }
        return normalized.map(\.displayName).joined(separator: ", ")
    }

    public static func normalizedStyles(_ styles: [DictationStyle]) -> [DictationStyle] {
        let set = Set(styles)
        return DictationStyle.allCases.filter { set.contains($0) }
    }
}

public struct DictationSnippet: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var trigger: String
    public var expansion: String

    public init(id: UUID = UUID(), trigger: String, expansion: String) {
        self.id = id
        self.trigger = trigger
        self.expansion = expansion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.trigger = (try? container.decodeIfPresent(String.self, forKey: .trigger)) ?? ""
        self.expansion = (try? container.decodeIfPresent(String.self, forKey: .expansion)) ?? ""
    }
}

/// Resolved cleanup state accounting for both explicit on/off and language compatibility
/// (e.g. Clear Local is English-only, so Spanish runs speech-only without altering the saved style).
public enum EffectiveCleanupState: Equatable, Sendable {
    case active(CleanupProvider)
    case bypassedForLanguage(CleanupProvider, DictationLanguage)
    case off

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    public var isBypassedForLanguage: Bool {
        if case .bypassedForLanguage = self { return true }
        return false
    }
}

/// How long the keyboard keeps the microphone stream hot after a dictation finishes while
/// the keyboard remains visible on screen. Always releases immediately on keyboard dismiss.
public enum KeepMicReadyDuration: String, Codable, CaseIterable, Sendable, Identifiable {
    case off
    case oneMinute
    case twoMinutes
    case fiveMinutes
    case whileOpen

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .oneMinute: "1 Minute"
        case .twoMinutes: "2 Minutes"
        case .fiveMinutes: "5 Minutes"
        case .whileOpen: "While Open"
        }
    }

    public var isEnabled: Bool {
        self != .off
    }

    /// Idle timeout in seconds after a dictation finishes before cooling down the mic,
    /// or `nil` when disabled (`.off`) or untimed until keyboard dismiss (`.whileOpen`).
    public var idleTimeoutSeconds: TimeInterval? {
        switch self {
        case .off, .whileOpen: nil
        case .oneMinute: 60
        case .twoMinutes: 120
        case .fiveMinutes: 300
        }
    }
}

public struct DictationConfig: Codable, Equatable, Sendable {
    public var transcriptionEngine: TranscriptionEngine
    public var provider: CleanupProvider {
        didSet {
            if provider != .off {
                if lastActiveProvider != provider {
                    lastActiveProvider = provider
                }
            } else if oldValue != .off {
                if lastActiveProvider != oldValue {
                    lastActiveProvider = oldValue
                }
            }
        }
    }
    public var lastActiveProvider: CleanupProvider {
        didSet {
            if lastActiveProvider == .off {
                lastActiveProvider = provider != .off ? provider : .applePrivateCloud
            }
        }
    }
    public var language: String
    /// Remembers that the user had selected `Auto` before entering a speech engine or cleanup
    /// provider that doesn't support `Auto` (Apple Speech or Clear Local), so leaving both
    /// restores `Auto` unless they explicitly chose a language.
    public var rememberedAutoLanguage: Bool
    public var vocabulary: [String: String]
    public var customDictionaries: [CustomDictionary]
    public var snippets: [DictationSnippet]
    public var style: DictationStyle
    public var numbersAsDigits: Bool
    public var useBulletPoints: Bool
    public var customInstructionsEnabled: Bool
    public var customInstructions: String
    public var hapticsEnabled: Bool
    public var saveHistory: Bool
    public var autoStartOnOpen: Bool
    public var keepMicReady: KeepMicReadyDuration
    public var fallbackToAppleOnDeviceCleanup: Bool

    public init(
        transcriptionEngine: TranscriptionEngine = .cohereNano,
        provider: CleanupProvider = .applePrivateCloud,
        lastActiveProvider: CleanupProvider? = nil,
        language: String = "en",
        rememberedAutoLanguage: Bool = false,
        vocabulary: [String: String] = ClearDictationConstants.defaultVocabulary,
        customDictionaries: [CustomDictionary] = [.defaultWork],
        snippets: [DictationSnippet] = [],
        style: DictationStyle = .naturalClean,
        numbersAsDigits: Bool = false,
        useBulletPoints: Bool = false,
        customInstructionsEnabled: Bool? = nil,
        customInstructions: String = "",
        hapticsEnabled: Bool = true,
        saveHistory: Bool = true,
        autoStartOnOpen: Bool = false,
        keepMicReady: KeepMicReadyDuration = .off,
        fallbackToAppleOnDeviceCleanup: Bool = false
    ) {
        self.transcriptionEngine = transcriptionEngine
        self.provider = provider
        if provider != .off {
            self.lastActiveProvider = provider
        } else if let lastActiveProvider, lastActiveProvider != .off {
            self.lastActiveProvider = lastActiveProvider
        } else {
            self.lastActiveProvider = .applePrivateCloud
        }
        self.language = language
        self.rememberedAutoLanguage = rememberedAutoLanguage
        self.vocabulary = vocabulary
        self.customDictionaries = customDictionaries
        self.snippets = snippets
        self.style = style
        self.numbersAsDigits = numbersAsDigits
        self.useBulletPoints = useBulletPoints
        self.customInstructions = customInstructions
        self.customInstructionsEnabled = customInstructionsEnabled
            ?? !customInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.hapticsEnabled = hapticsEnabled
        self.saveHistory = saveHistory
        self.autoStartOnOpen = autoStartOnOpen
        self.keepMicReady = keepMicReady
        self.fallbackToAppleOnDeviceCleanup = fallbackToAppleOnDeviceCleanup
    }

    public static let `default` = DictationConfig()

    public var isCleanupEnabled: Bool {
        provider != .off
    }

    /// True when both the active speech engine and cleanup provider support `Auto` mode.
    public var supportsAutoLanguage: Bool {
        transcriptionEngine.supportsAutoLanguage && provider.supportsAutoLanguage
    }

    /// Language visibly active for UI controls and transcription. While Apple Speech or Clear Local
    /// is active, `Auto` resolves to `English`.
    public var resolvedLanguage: DictationLanguage {
        let raw = DictationLanguage.resolved(from: language)
        if raw == .auto && !supportsAutoLanguage {
            return .english
        }
        return raw
    }

    /// Language choices exposed in the keyboard, Home, and Settings for the active speech engine
    /// and cleanup provider.
    public var availableLanguages: [DictationLanguage] {
        supportsAutoLanguage ? DictationLanguage.allCases : [.english, .spanish]
    }

    /// Effective cleanup state combining the provider toggle with language support.
    public var effectiveCleanupState: EffectiveCleanupState {
        guard isCleanupEnabled else { return .off }
        let activeLang = resolvedLanguage
        if provider.supportsCleanup(for: activeLang) {
            return .active(provider)
        }
        return .bypassedForLanguage(provider, activeLang)
    }

    public var isEffectiveCleanupActive: Bool {
        effectiveCleanupState.isActive
    }

    public var isCleanupBypassedForLanguage: Bool {
        effectiveCleanupState.isBypassedForLanguage
    }

    /// True only when Clear Local is active AND will actually run for the current language (not Spanish).
    public var needsLocalCleanupModel: Bool {
        provider == .localCleanup && effectiveCleanupState.isActive
    }

    /// True when re-enabling cleanup via a writing style would activate English-only Clear Local while Spanish is selected.
    public var requiresEnglishSwitchToEnableStyle: Bool {
        !isCleanupEnabled && resolvedActiveProvider == .localCleanup && resolvedLanguage == .spanish
    }

    /// The non-`.off` cleanup provider to restore when re-enabling cleanup from the keyboard or Home.
    public var resolvedActiveProvider: CleanupProvider {
        if provider != .off {
            return provider
        }
        return lastActiveProvider != .off ? lastActiveProvider : .applePrivateCloud
    }

    /// The active or remembered cleanup provider if supported on `hardware`, or `nil` when cleanup
    /// is off and no hardware-supported provider has been selected yet (e.g. fresh `< 8 GB` install).
    public func displayActiveProvider(for hardware: DeviceHardwareProfile) -> CleanupProvider? {
        if provider != .off {
            return provider
        }
        guard lastActiveProvider != .off, hardware.isCleanupProviderSupported(lastActiveProvider) else {
            return nil
        }
        return lastActiveProvider
    }

    public mutating func applyLanguageSelection(_ newLanguage: DictationLanguage) {
        let effective = (!supportsAutoLanguage && newLanguage == .auto) ? .english : newLanguage
        language = effective.rawValue
        rememberedAutoLanguage = false
    }

    public mutating func applyTranscriptionEngineChange(_ newEngine: TranscriptionEngine) {
        let wasAutoSupported = supportsAutoLanguage
        transcriptionEngine = newEngine
        reconcileLanguageForAutoSupportChange(
            wasAutoSupported: wasAutoSupported,
            isAutoSupported: supportsAutoLanguage
        )
    }

    public mutating func applyProviderChange(_ newProvider: CleanupProvider) {
        let wasAutoSupported = supportsAutoLanguage
        provider = newProvider
        reconcileLanguageForAutoSupportChange(
            wasAutoSupported: wasAutoSupported,
            isAutoSupported: supportsAutoLanguage
        )
    }

    public mutating func setCleanupEnabled(_ enabled: Bool) {
        let wasAutoSupported = supportsAutoLanguage
        if enabled {
            if provider == .off {
                provider = resolvedActiveProvider
            }
        } else if provider != .off {
            provider = .off
        }
        reconcileLanguageForAutoSupportChange(
            wasAutoSupported: wasAutoSupported,
            isAutoSupported: supportsAutoLanguage
        )
    }

    public mutating func switchToEnglishAndEnableStyle(_ targetStyle: DictationStyle) {
        let wasAutoSupported = supportsAutoLanguage
        language = DictationLanguage.english.rawValue
        rememberedAutoLanguage = false
        if provider == .off {
            provider = resolvedActiveProvider
        }
        style = targetStyle
        reconcileLanguageForAutoSupportChange(
            wasAutoSupported: wasAutoSupported,
            isAutoSupported: supportsAutoLanguage
        )
    }

    private mutating func reconcileLanguageForAutoSupportChange(
        wasAutoSupported: Bool,
        isAutoSupported: Bool
    ) {
        let rawLang = DictationLanguage.resolved(from: language)
        if !isAutoSupported {
            if rawLang == .auto {
                language = DictationLanguage.english.rawValue
                rememberedAutoLanguage = true
            }
        } else if !wasAutoSupported && rememberedAutoLanguage {
            if rawLang == .english {
                language = DictationLanguage.auto.rawValue
            }
            rememberedAutoLanguage = false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DictationConfig.default
        self.transcriptionEngine = (try? container.decodeIfPresent(TranscriptionEngine.self, forKey: .transcriptionEngine)) ?? defaults.transcriptionEngine
        let decodedProvider = (try? container.decodeIfPresent(CleanupProvider.self, forKey: .provider)) ?? defaults.provider
        self.provider = decodedProvider
        if decodedProvider != .off {
            self.lastActiveProvider = decodedProvider
        } else if let decodedLastActive = try? container.decodeIfPresent(CleanupProvider.self, forKey: .lastActiveProvider),
                  decodedLastActive != .off {
            self.lastActiveProvider = decodedLastActive
        } else {
            self.lastActiveProvider = .applePrivateCloud
        }
        self.language = (try? container.decodeIfPresent(String.self, forKey: .language)) ?? defaults.language
        self.rememberedAutoLanguage = (try? container.decodeIfPresent(Bool.self, forKey: .rememberedAutoLanguage)) ?? false
        self.vocabulary = (try? container.decodeIfPresent([String: String].self, forKey: .vocabulary)) ?? defaults.vocabulary
        self.customDictionaries = (try? container.decodeIfPresent(LossyCodableArray<CustomDictionary>.self, forKey: .customDictionaries))?.elements ?? defaults.customDictionaries
        self.snippets = (try? container.decodeIfPresent(LossyCodableArray<DictationSnippet>.self, forKey: .snippets))?.elements ?? defaults.snippets
        self.style = (try? container.decodeIfPresent(DictationStyle.self, forKey: .style)) ?? defaults.style
        self.numbersAsDigits = (try? container.decodeIfPresent(Bool.self, forKey: .numbersAsDigits)) ?? defaults.numbersAsDigits
        self.useBulletPoints = (try? container.decodeIfPresent(Bool.self, forKey: .useBulletPoints)) ?? defaults.useBulletPoints
        let decodedCustomInstructions = (try? container.decodeIfPresent(String.self, forKey: .customInstructions)) ?? defaults.customInstructions
        self.customInstructions = decodedCustomInstructions
        if let decodedCustomEnabled = try? container.decodeIfPresent(Bool.self, forKey: .customInstructionsEnabled) {
            self.customInstructionsEnabled = decodedCustomEnabled
        } else {
            // Migrate existing saved custom instructions once; explicit Off is preserved thereafter.
            self.customInstructionsEnabled = !decodedCustomInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        self.hapticsEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .hapticsEnabled)) ?? defaults.hapticsEnabled
        self.saveHistory = (try? container.decodeIfPresent(Bool.self, forKey: .saveHistory)) ?? defaults.saveHistory
        self.autoStartOnOpen = (try? container.decodeIfPresent(Bool.self, forKey: .autoStartOnOpen)) ?? defaults.autoStartOnOpen
        self.keepMicReady = (try? container.decodeIfPresent(KeepMicReadyDuration.self, forKey: .keepMicReady)) ?? defaults.keepMicReady
        self.fallbackToAppleOnDeviceCleanup = (try? container.decodeIfPresent(Bool.self, forKey: .fallbackToAppleOnDeviceCleanup)) ?? defaults.fallbackToAppleOnDeviceCleanup
    }

    /// Returns the General dictionary merged with every custom dictionary linked to `targetStyle`.
    /// Linked style-specific dictionary entries override General entries case-insensitively on collision.
    public func effectiveVocabulary(for targetStyle: DictationStyle) -> [String: String] {
        var merged: [String: String] = [:]
        var canonicalKeyByLower: [String: String] = [:]

        func insert(_ entries: [String: String]) {
            for term in entries.keys.sorted() {
                let cleanTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanTerm.isEmpty else { continue }
                let cleanRule = (entries[term] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let key = cleanTerm.precomposedStringWithCanonicalMapping.lowercased()
                if let prior = canonicalKeyByLower[key], prior != cleanTerm {
                    merged.removeValue(forKey: prior)
                }
                merged[cleanTerm] = cleanRule
                canonicalKeyByLower[key] = cleanTerm
            }
        }

        insert(vocabulary)
        for dictionary in customDictionaries where dictionary.linkedStyles.contains(targetStyle) {
            insert(dictionary.entries)
        }
        return merged
    }

    /// The combined active vocabulary for the currently selected `style`.
    public var effectiveVocabulary: [String: String] {
        effectiveVocabulary(for: style)
    }

    /// Custom dictionaries linked to `targetStyle`.
    public func linkedDictionaries(for targetStyle: DictationStyle) -> [CustomDictionary] {
        customDictionaries.filter { $0.linkedStyles.contains(targetStyle) }
    }

    /// Total number of terms across the General dictionary and all custom dictionaries.
    public var totalVocabularyCount: Int {
        vocabulary.count + customDictionaries.reduce(0) { $0 + $1.entries.count }
    }

    /// Formatting toggle prompt rules active across all cleanup providers.
    public var formattingInstructions: [String] {
        var lines: [String] = []
        if numbersAsDigits {
            lines.append(ClearDictationConstants.numbersAsDigitsInstruction)
        }
        if useBulletPoints {
            lines.append(ClearDictationConstants.useBulletPointsInstruction)
        }
        return lines
    }

    /// Trimmed custom instructions when `customInstructionsEnabled` is `true`, otherwise `""`.
    public var effectiveCustomInstructions: String {
        guard customInstructionsEnabled else { return "" }
        return customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether custom instructions are currently enabled and contain non-whitespace text.
    public var hasActiveCustomInstructions: Bool {
        !effectiveCustomInstructions.isEmpty
    }

    /// Valid voice snippets mapped as `Spoken Trigger -> Exact Replacement` (deduplicated case-insensitively).
    public var effectiveSnippets: [String: String] {
        var result: [String: String] = [:]
        var canonicalTriggerByLower: [String: String] = [:]
        for snippet in snippets {
            let trigger = snippet.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            let expansion = snippet.expansion.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty, !expansion.isEmpty else { continue }
            let key = trigger.precomposedStringWithCanonicalMapping.lowercased()
            if let prior = canonicalTriggerByLower[key], prior != trigger {
                result.removeValue(forKey: prior)
            }
            result[trigger] = expansion
            canonicalTriggerByLower[key] = trigger
        }
        return result
    }
}

/// Phase-by-phase microphone startup telemetry captured from Dictate touch-down until
/// the first live hardware audio frame arrives in the keyboard extension.
public struct CaptureStartupMetrics: Codable, Equatable, Sendable {
    public let totalMs: Int
    public let pageWaitMs: Int
    public let getUserMediaMs: Int?
    public let audioGraphMs: Int?
    public let firstAudioMs: Int?
    public let reusedWebView: Bool
    public let reusedAudioContext: Bool
    public let reusedMicStream: Bool
    public let watchdogRecovered: Bool

    public init(
        totalMs: Int,
        pageWaitMs: Int = 0,
        getUserMediaMs: Int? = nil,
        audioGraphMs: Int? = nil,
        firstAudioMs: Int? = nil,
        reusedWebView: Bool = false,
        reusedAudioContext: Bool = false,
        reusedMicStream: Bool = false,
        watchdogRecovered: Bool = false
    ) {
        self.totalMs = max(0, totalMs)
        self.pageWaitMs = max(0, pageWaitMs)
        self.getUserMediaMs = getUserMediaMs.map { max(0, $0) }
        self.audioGraphMs = audioGraphMs.map { max(0, $0) }
        self.firstAudioMs = firstAudioMs.map { max(0, $0) }
        self.reusedWebView = reusedWebView
        self.reusedAudioContext = reusedAudioContext
        self.reusedMicStream = reusedMicStream
        self.watchdogRecovered = watchdogRecovered
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.totalMs = max(0, (try? container.decode(Int.self, forKey: .totalMs)) ?? 0)
        self.pageWaitMs = max(0, (try? container.decodeIfPresent(Int.self, forKey: .pageWaitMs)) ?? 0)
        self.getUserMediaMs = (try? container.decodeIfPresent(Int.self, forKey: .getUserMediaMs)).map { max(0, $0) }
        self.audioGraphMs = (try? container.decodeIfPresent(Int.self, forKey: .audioGraphMs)).map { max(0, $0) }
        self.firstAudioMs = (try? container.decodeIfPresent(Int.self, forKey: .firstAudioMs)).map { max(0, $0) }
        self.reusedWebView = (try? container.decodeIfPresent(Bool.self, forKey: .reusedWebView)) ?? false
        self.reusedAudioContext = (try? container.decodeIfPresent(Bool.self, forKey: .reusedAudioContext)) ?? false
        self.reusedMicStream = (try? container.decodeIfPresent(Bool.self, forKey: .reusedMicStream)) ?? false
        self.watchdogRecovered = (try? container.decodeIfPresent(Bool.self, forKey: .watchdogRecovered)) ?? false
    }
}

/// Per-dictation runtime telemetry for on-device `Clear Local` cleanup, separating model reload
/// overhead (`loadMs`) from actual token prefill/decode inference (`inferMs`) and recording live
/// keyboard Jetsam / Neural Engine headroom.
public struct LocalCleanupMetrics: Codable, Equatable, Sendable {
    public let loadMs: Int
    public let inferMs: Int
    public let cacheHit: Bool
    public let loadAttempts: Int
    public let evictedPeerBeforeLoad: Bool
    public let retriedAfterPeerEviction: Bool
    public let preLoadAvailableMB: Int?
    public let postLoadAvailableMB: Int?
    public let postLoadNeuralMB: Int?
    public let usedChunkedPrefill: Bool?
    public let prefillMs: Int?
    public let decodeMs: Int?
    public let promptTokens: Int?
    public let outputTokens: Int?
    public let chunkCount: Int?

    public init(
        loadMs: Int,
        inferMs: Int,
        cacheHit: Bool,
        loadAttempts: Int = 0,
        evictedPeerBeforeLoad: Bool = false,
        retriedAfterPeerEviction: Bool = false,
        preLoadAvailableMB: Int? = nil,
        postLoadAvailableMB: Int? = nil,
        postLoadNeuralMB: Int? = nil,
        usedChunkedPrefill: Bool? = nil,
        prefillMs: Int? = nil,
        decodeMs: Int? = nil,
        promptTokens: Int? = nil,
        outputTokens: Int? = nil,
        chunkCount: Int? = nil
    ) {
        self.loadMs = max(0, loadMs)
        self.inferMs = max(0, inferMs)
        self.cacheHit = cacheHit
        self.loadAttempts = max(0, loadAttempts)
        self.evictedPeerBeforeLoad = evictedPeerBeforeLoad
        self.retriedAfterPeerEviction = retriedAfterPeerEviction
        self.preLoadAvailableMB = preLoadAvailableMB
        self.postLoadAvailableMB = postLoadAvailableMB
        self.postLoadNeuralMB = postLoadNeuralMB
        self.usedChunkedPrefill = usedChunkedPrefill
        self.prefillMs = prefillMs.map { max(0, $0) }
        self.decodeMs = decodeMs.map { max(0, $0) }
        self.promptTokens = promptTokens.map { max(0, $0) }
        self.outputTokens = outputTokens.map { max(0, $0) }
        self.chunkCount = chunkCount.map { max(0, $0) }
    }
}

public struct DictationHistoryItem: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let rawTranscript: String
    public let cleanedText: String
    public let transcriptionEngine: TranscriptionEngine?
    public let provider: CleanupProvider
    public let model: String
    public let style: DictationStyle?
    public let language: String?
    public let transcriptionMs: Int
    public let cleanupMs: Int
    public let cachedInputTokens: Int?
    public let fallbackReason: CleanupFallbackReason?
    public let fallbackDetail: String?
    public let attemptedCloudMs: Int?
    public let micStart: CaptureStartupMetrics?
    public let localCleanup: LocalCleanupMetrics?

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        rawTranscript: String,
        cleanedText: String,
        transcriptionEngine: TranscriptionEngine? = nil,
        provider: CleanupProvider,
        model: String,
        style: DictationStyle? = nil,
        language: String? = nil,
        transcriptionMs: Int,
        cleanupMs: Int,
        cachedInputTokens: Int? = nil,
        fallbackReason: CleanupFallbackReason? = nil,
        fallbackDetail: String? = nil,
        attemptedCloudMs: Int? = nil,
        micStart: CaptureStartupMetrics? = nil,
        localCleanup: LocalCleanupMetrics? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.rawTranscript = rawTranscript
        self.cleanedText = cleanedText
        self.transcriptionEngine = transcriptionEngine
        self.provider = provider
        self.model = model
        self.style = style
        self.language = language
        self.transcriptionMs = transcriptionMs
        self.cleanupMs = cleanupMs
        self.cachedInputTokens = cachedInputTokens
        self.fallbackReason = fallbackReason
        let trimmedDetail = fallbackDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fallbackDetail = (trimmedDetail?.isEmpty == false) ? trimmedDetail : nil
        self.attemptedCloudMs = attemptedCloudMs
        self.micStart = micStart
        self.localCleanup = localCleanup
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        self.rawTranscript = (try? container.decodeIfPresent(String.self, forKey: .rawTranscript)) ?? ""
        self.cleanedText = (try? container.decodeIfPresent(String.self, forKey: .cleanedText)) ?? ""
        if let rawEngine = try? container.decodeIfPresent(String.self, forKey: .transcriptionEngine) {
            self.transcriptionEngine = TranscriptionEngine(rawValue: rawEngine)
        } else {
            self.transcriptionEngine = nil
        }
        self.provider = (try? container.decodeIfPresent(CleanupProvider.self, forKey: .provider)) ?? .applePrivateCloud
        self.model = (try? container.decodeIfPresent(String.self, forKey: .model)) ?? ""
        if let rawStyle = try? container.decodeIfPresent(String.self, forKey: .style) {
            self.style = DictationStyle(rawValue: rawStyle)
        } else {
            self.style = nil
        }
        self.language = try? container.decodeIfPresent(String.self, forKey: .language)
        self.transcriptionMs = (try? container.decodeIfPresent(Int.self, forKey: .transcriptionMs)) ?? 0
        self.cleanupMs = (try? container.decodeIfPresent(Int.self, forKey: .cleanupMs)) ?? 0
        self.cachedInputTokens = try? container.decodeIfPresent(Int.self, forKey: .cachedInputTokens)
        if let rawReason = try? container.decodeIfPresent(String.self, forKey: .fallbackReason) {
            self.fallbackReason = CleanupFallbackReason(rawValue: rawReason)
        } else {
            self.fallbackReason = nil
        }
        let rawDetail = try? container.decodeIfPresent(String.self, forKey: .fallbackDetail)
        let trimmedDetail = rawDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fallbackDetail = (trimmedDetail?.isEmpty == false) ? trimmedDetail : nil
        self.attemptedCloudMs = try? container.decodeIfPresent(Int.self, forKey: .attemptedCloudMs)
        self.micStart = try? container.decodeIfPresent(CaptureStartupMetrics.self, forKey: .micStart)
        self.localCleanup = try? container.decodeIfPresent(LocalCleanupMetrics.self, forKey: .localCleanup)
    }
}

/// Structured, human-readable JSON export bundle for inspecting on-device dictation history,
/// latency telemetry, model metadata, and active dictionary/style settings.
public struct DictationHistoryExport: Codable, Equatable, Sendable {
    public struct ModelStats: Codable, Equatable, Sendable {
        public let model: String
        public let count: Int
        public let averageTranscriptionMs: Int
        public let averageCleanupMs: Int
        public let p50CleanupMs: Int
        public let p95CleanupMs: Int
        public let fallbackCount: Int
    }

    public struct Summary: Codable, Equatable, Sendable {
        public let totalItems: Int
        public let changedCount: Int
        public let fallbackCount: Int
        public let averageMicStartMs: Int?
        public let averageTranscriptionMs: Int
        public let averageCleanupMs: Int
        public let p50CleanupMs: Int
        public let p95CleanupMs: Int
        public let byModel: [ModelStats]
    }

    public struct SettingsSnapshot: Codable, Equatable, Sendable {
        public let provider: String
        public let transcriptionEngine: String
        public let style: String
        public let language: String
        public let numbersAsDigits: Bool
        public let useBulletPoints: Bool
        public let customInstructions: String
        public let effectiveVocabulary: [String: String]
        public let snippets: [String: String]

        public init(
            provider: String,
            transcriptionEngine: String,
            style: String,
            language: String,
            numbersAsDigits: Bool = false,
            useBulletPoints: Bool = false,
            customInstructions: String,
            effectiveVocabulary: [String: String],
            snippets: [String: String]
        ) {
            self.provider = provider
            self.transcriptionEngine = transcriptionEngine
            self.style = style
            self.language = language
            self.numbersAsDigits = numbersAsDigits
            self.useBulletPoints = useBulletPoints
            self.customInstructions = customInstructions
            self.effectiveVocabulary = effectiveVocabulary
            self.snippets = snippets
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.provider = try container.decode(String.self, forKey: .provider)
            self.transcriptionEngine = try container.decode(String.self, forKey: .transcriptionEngine)
            self.style = try container.decode(String.self, forKey: .style)
            self.language = try container.decode(String.self, forKey: .language)
            self.numbersAsDigits = (try? container.decodeIfPresent(Bool.self, forKey: .numbersAsDigits)) ?? false
            self.useBulletPoints = (try? container.decodeIfPresent(Bool.self, forKey: .useBulletPoints)) ?? false
            self.customInstructions = try container.decode(String.self, forKey: .customInstructions)
            self.effectiveVocabulary = try container.decode([String: String].self, forKey: .effectiveVocabulary)
            self.snippets = try container.decode([String: String].self, forKey: .snippets)
        }
    }

    public struct Item: Codable, Equatable, Sendable {
        public let id: UUID
        public let createdAt: Date
        public let rawTranscript: String
        public let cleanedText: String
        public let changed: Bool
        public let transcriptionEngine: String?
        public let provider: String
        public let model: String
        public let style: String?
        public let language: String?
        public let transcriptionMs: Int
        public let cleanupMs: Int
        public let totalMs: Int
        public let cachedInputTokens: Int?
        public let fallbackReason: String?
        public let fallbackDetail: String?
        public let attemptedCloudMs: Int?
        public let micStart: CaptureStartupMetrics?
        public let localCleanup: LocalCleanupMetrics?
    }

    public let formatVersion: Int
    public let exportedAt: Date
    public let appVersion: String?
    public let buildNumber: String?
    public let localCleanupRelease: String
    public let itemCount: Int
    public let summary: Summary
    public let currentSettings: SettingsSnapshot?
    public let items: [Item]

    public init(
        items historyItems: [DictationHistoryItem],
        config: DictationConfig? = nil,
        exportedAt: Date = Date(),
        appVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        buildNumber: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        localCleanupRelease: String = LocalCleanupModelStore.release.tag
    ) {
        self.formatVersion = 1
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.localCleanupRelease = localCleanupRelease
        self.itemCount = historyItems.count

        let mapped: [Item] = historyItems.map { item in
            Item(
                id: item.id,
                createdAt: item.createdAt,
                rawTranscript: item.rawTranscript,
                cleanedText: item.cleanedText,
                changed: item.cleanedText != item.rawTranscript,
                transcriptionEngine: item.transcriptionEngine?.shortName,
                provider: item.provider.rawValue,
                model: item.model,
                style: item.style?.displayName,
                language: item.language,
                transcriptionMs: item.transcriptionMs,
                cleanupMs: item.cleanupMs,
                totalMs: item.transcriptionMs + item.cleanupMs,
                cachedInputTokens: item.cachedInputTokens,
                fallbackReason: item.fallbackReason?.rawValue,
                fallbackDetail: item.fallbackDetail,
                attemptedCloudMs: item.attemptedCloudMs,
                micStart: item.micStart,
                localCleanup: item.localCleanup
            )
        }
        self.items = mapped

        let grouped = Dictionary(grouping: historyItems, by: \.model)
        let byModel: [ModelStats] = grouped.keys.sorted().map { modelName in
            let group = grouped[modelName] ?? []
            let sttValues = group.map(\.transcriptionMs)
            let cleanValues = group.map(\.cleanupMs).sorted()
            return ModelStats(
                model: modelName,
                count: group.count,
                averageTranscriptionMs: Self.mean(sttValues),
                averageCleanupMs: Self.mean(cleanValues),
                p50CleanupMs: Self.percentile(cleanValues, 0.50),
                p95CleanupMs: Self.percentile(cleanValues, 0.95),
                fallbackCount: group.filter { $0.fallbackReason != nil }.count
            )
        }

        let allSTT = historyItems.map(\.transcriptionMs)
        let allClean = historyItems.map(\.cleanupMs).sorted()
        let micStarts = historyItems.compactMap { $0.micStart?.totalMs }
        self.summary = Summary(
            totalItems: historyItems.count,
            changedCount: historyItems.filter { $0.cleanedText != $0.rawTranscript }.count,
            fallbackCount: historyItems.filter { $0.fallbackReason != nil }.count,
            averageMicStartMs: micStarts.isEmpty ? nil : Self.mean(micStarts),
            averageTranscriptionMs: Self.mean(allSTT),
            averageCleanupMs: Self.mean(allClean),
            p50CleanupMs: Self.percentile(allClean, 0.50),
            p95CleanupMs: Self.percentile(allClean, 0.95),
            byModel: byModel
        )

        if let config {
            self.currentSettings = SettingsSnapshot(
                provider: config.provider.rawValue,
                transcriptionEngine: config.transcriptionEngine.shortName,
                style: config.style.displayName,
                language: config.resolvedLanguage.rawValue,
                numbersAsDigits: config.numbersAsDigits,
                useBulletPoints: config.useBulletPoints,
                customInstructions: config.effectiveCustomInstructions,
                effectiveVocabulary: config.effectiveVocabulary,
                snippets: config.effectiveSnippets
            )
        } else {
            self.currentSettings = nil
        }
    }

    public var suggestedFileName: String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd-HHmm"
        return "ClearDictation-History-\(fmt.string(from: exportedAt)).json"
    }

    public func encodePrettyJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public func encodePrettyJSONString() throws -> String {
        String(decoding: try encodePrettyJSON(), as: UTF8.self)
    }

    private static func mean(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / values.count
    }

    private static func percentile(_ sorted: [Int], _ p: Double) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * p)) - 1))
        return sorted[idx]
    }
}

/// Decodes a JSON array element-by-element so a single malformed item never wipes out valid siblings.
struct LossyCodableArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct IgnoredValue: Decodable {}

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        if let count = container.count {
            decoded.reserveCapacity(count)
        }
        while !container.isAtEnd {
            let indexBefore = container.currentIndex
            if (try? container.decodeNil()) == true {
                continue
            }
            if let element = try? container.decode(Element.self) {
                decoded.append(element)
            } else {
                _ = try? container.decode(IgnoredValue.self)
            }
            if container.currentIndex == indexBefore {
                break
            }
        }
        self.elements = decoded
    }
}

public struct LocalTranscriptionOutput: Sendable, Equatable {
    public let text: String
    public let engine: TranscriptionEngine

    public init(text: String, engine: TranscriptionEngine) {
        self.text = text
        self.engine = engine
    }
}

/// Bounded read-only slice of surrounding text around the host app's insertion cursor so cleanup
/// handles mid-sentence capitalization, trailing punctuation, and name/term spelling consistency
/// without sending large documents or invalidating KV-cached system prompts.
public struct CursorContext: Equatable, Sendable {
    public static let maxBeforeCharacters = 200
    public static let maxAfterCharacters = 60

    public let beforeCursor: String
    public let afterCursor: String

    public init?(beforeCursor: String?, afterCursor: String? = nil) {
        let boundedBefore = Self.boundedSuffix(beforeCursor ?? "", maxCharacters: Self.maxBeforeCharacters)
        let boundedAfter = Self.boundedPrefix(afterCursor ?? "", maxCharacters: Self.maxAfterCharacters)
        guard !boundedBefore.isEmpty || !boundedAfter.isEmpty else {
            return nil
        }
        self.beforeCursor = boundedBefore
        self.afterCursor = boundedAfter
    }

    private static func boundedSuffix(_ text: String, maxCharacters: Int) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let recentLines = lines.suffix(2).joined(separator: "\n")
        guard !recentLines.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        guard recentLines.count > maxCharacters else {
            return recentLines
        }
        let slice = String(recentLines.suffix(maxCharacters))
        if let wsIndex = slice.firstIndex(where: { $0.isWhitespace || $0.isNewline }) {
            let afterWS = slice[wsIndex...].drop(while: { $0.isWhitespace || $0.isNewline })
            if !afterWS.isEmpty {
                return String(afterWS)
            }
        }
        return slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : slice
    }

    private static func boundedPrefix(_ text: String, maxCharacters: Int) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? text
        guard !firstLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        guard firstLine.count > maxCharacters else {
            return firstLine
        }
        let slice = String(firstLine.prefix(maxCharacters))
        if let wsIndex = slice.lastIndex(where: { $0.isWhitespace || $0.isNewline }) {
            let beforeWS = String(slice[..<wsIndex])
            if !beforeWS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return beforeWS
            }
        }
        return slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : slice
    }
}

public struct HeldDictation: Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let createdAt: Date

    public init(id: UUID = UUID(), text: String, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
    }
}

public enum PipelineStage: Sendable, Equatable {
    case transcribing
    case cleaningUp
}

public enum CleanupOutcome: String, Codable, Equatable, Sendable {
    case cleaned
    case off
    case onDeviceFallback
    case rawFallback
}

public enum CleanupFallbackReason: String, Codable, Equatable, Sendable {
    case offline
    case quotaLimitReached
    case unavailable
    case guardrailRefusal
    case timeout
    case emptyResponse
    case invalidOutput
    case error

    public var displayName: String {
        switch self {
        case .offline:
            "Offline"
        case .quotaLimitReached:
            "Limit reached"
        case .unavailable:
            "Unavailable"
        case .guardrailRefusal:
            "Safety filter"
        case .timeout:
            "Timed out"
        case .emptyResponse:
            "Empty response"
        case .invalidOutput:
            "Unexpected cleanup"
        case .error:
            "Cleanup error"
        }
    }

    public var defaultSummary: String {
        switch self {
        case .offline:
            "No internet connection."
        case .quotaLimitReached:
            "Cleanup limit reached."
        case .unavailable:
            "Cleanup service was unavailable."
        case .guardrailRefusal:
            "Safety filter refused this transcript."
        case .timeout:
            "Cleanup timed out before responding."
        case .emptyResponse:
            "Cleanup returned empty text."
        case .invalidOutput:
            "Cleanup changed too much of the dictation. The original transcript was kept."
        case .error:
            "Cleanup encountered an unexpected error."
        }
    }
}

public struct DictationResult: Sendable, Equatable {
    public let rawTranscript: String
    public let cleanedText: String
    public let transcriptionEngine: TranscriptionEngine?
    public let transcriptionMs: Int
    public let cleanupMs: Int
    public let cachedInputTokens: Int?
    public let usedOfflineFallback: Bool
    public let cleanupOutcome: CleanupOutcome
    public let fallbackProvider: CleanupProvider?
    public let fallbackReason: CleanupFallbackReason?
    public let fallbackDetail: String?
    public let attemptedCloudMs: Int?
    public let localCleanupMetrics: LocalCleanupMetrics?

    public init(
        rawTranscript: String,
        cleanedText: String,
        transcriptionEngine: TranscriptionEngine? = nil,
        transcriptionMs: Int,
        cleanupMs: Int,
        cachedInputTokens: Int? = nil,
        usedOfflineFallback: Bool = false,
        cleanupOutcome: CleanupOutcome? = nil,
        fallbackProvider: CleanupProvider? = nil,
        fallbackReason: CleanupFallbackReason? = nil,
        fallbackDetail: String? = nil,
        attemptedCloudMs: Int? = nil,
        localCleanupMetrics: LocalCleanupMetrics? = nil
    ) {
        self.rawTranscript = rawTranscript
        self.cleanedText = cleanedText
        self.transcriptionEngine = transcriptionEngine
        self.transcriptionMs = transcriptionMs
        self.cleanupMs = cleanupMs
        self.cachedInputTokens = cachedInputTokens
        self.usedOfflineFallback = usedOfflineFallback
        if let cleanupOutcome {
            self.cleanupOutcome = cleanupOutcome
        } else if usedOfflineFallback {
            self.cleanupOutcome = (cleanupMs > 0 || cleanedText != rawTranscript) ? .onDeviceFallback : .rawFallback
        } else {
            self.cleanupOutcome = .cleaned
        }
        self.fallbackProvider = fallbackProvider
        self.fallbackReason = fallbackReason
        let trimmedDetail = fallbackDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fallbackDetail = (trimmedDetail?.isEmpty == false) ? trimmedDetail : nil
        self.attemptedCloudMs = attemptedCloudMs
        self.localCleanupMetrics = localCleanupMetrics
    }
}
