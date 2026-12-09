import Foundation

public enum CleanupProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case applePrivateCloud
    case appleIntelligence
    case openAI
    case anthropic
    case gemini

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Google Gemini"
        case .applePrivateCloud: "Apple Private Cloud"
        case .appleIntelligence: "Apple On-Device"
        }
    }

    public var defaultModel: String {
        switch self {
        case .openAI: "gpt-6.2-sol"
        case .anthropic: "claude-haiku-5-5"
        case .gemini: "gemini-4-hydrogen"
        case .applePrivateCloud: "apple-private-cloud"
        case .appleIntelligence: "apple-on-device"
        }
    }

    public var isOnDevice: Bool {
        self == .appleIntelligence
    }

    public var isAppleManaged: Bool {
        self == .appleIntelligence || self == .applePrivateCloud
    }

    public var requiresAPIKey: Bool {
        !isAppleManaged
    }
}

public enum TranscriptionEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    case cohereNano
    case appleSpeech

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cohereNano: "Cohere Transcribe 2.0 Nano"
        case .appleSpeech: "Apple Speech"
        }
    }

    public var shortName: String {
        switch self {
        case .cohereNano: "Cohere Nano"
        case .appleSpeech: "Apple Speech"
        }
    }

    public var shortBadge: String {
        switch self {
        case .cohereNano: "COHERE NANO"
        case .appleSpeech: "APPLE LOCAL"
        }
    }

    public var subtitle: String {
        switch self {
        case .cohereNano: "On-device Cohere Transcribe 2.0 Nano (Neural Engine) · falls back to raw transcript when offline."
        case .appleSpeech: "Built-in iOS 26 Apple Speech (0 MB download) · falls back to raw transcript when offline."
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = TranscriptionEngine(rawValue: raw) ?? .cohereNano
    }
}

public enum ReasoningEffort: String, Codable, CaseIterable, Sendable, Identifiable {
    case low
    case medium
    case high

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }
}

public enum OpenAIServiceTier: String, Codable, CaseIterable, Sendable, Identifiable {
    case fast
    case standard

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fast: "Fast"
        case .standard: "Standard"
        }
    }
}

public enum DictationLanguage: String, Codable, CaseIterable, Sendable, Identifiable {
    case english = "en"
    case spanish = "es"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .english: "English"
        case .spanish: "Spanish"
        }
    }

    public static func resolved(from code: String) -> DictationLanguage {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "es" || normalized.hasPrefix("es-") || normalized.hasPrefix("es_") {
            return .spanish
        }
        return .english
    }
}

public enum DictationStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    case naturalClean
    case conciseChat
    case work
    case polishedEmail
    case veryCasual

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .naturalClean: "Natural Clean"
        case .conciseChat: "Concise Chat"
        case .work: "Work"
        case .polishedEmail: "Polished Email"
        case .veryCasual: "very casual"
        }
    }

    public var subtitle: String {
        switch self {
        case .naturalClean: "Self-corrections, filler removal & clean punctuation"
        case .conciseChat: "Tight, conversational phrasing for Messages & Slack"
        case .work: "Clear, professional phrasing for work emails, Slack & meetings"
        case .polishedEmail: "Clear structure, grammar & professional tone"
        case .veryCasual: "lowercase, relaxed punctuation"
        }
    }

    public var exampleText: String {
        switch self {
        case .naturalClean:
            "Tell Sophie I'm leaving in 5 minutes and picking up coffee on the way."
        case .conciseChat:
            "Leaving in 5, grabbing coffee on the way"
        case .work:
            "Following up on the Q3 roadmap—let's align with the team before Friday's review."
        case .polishedEmail:
            "Hi team, I'll send over the updated deck by 3:00 PM today. Let me know if you have any feedback."
        case .veryCasual:
            "hey are you free for lunch tomorrow? let's do 12 if that works for you"
        }
    }

    public var instruction: String? {
        switch self {
        case .naturalClean:
            nil
        case .conciseChat:
            "Keep phrasing tight and conversational for chat apps (Messages, Slack, WhatsApp). Preserve the speaker's exact intent while trimming rambling phrasing and avoiding overly stiff punctuation."
        case .work:
            "Use crisp, professional phrasing suited for workplace communication (emails, Slack, Teams, and meeting follow-ups). Keep the speaker's natural voice while accurately preserving technical terms, acronyms, and workplace vocabulary."
        case .polishedEmail:
            "Use clear paragraph breaks, crisp grammar, and polished punctuation suited for professional email or notes while keeping the speaker's natural voice."
        case .veryCasual:
            "Write in a very casual texting style: use lowercase at the start of sentences unless it is a proper noun or 'I', keep question marks, and omit trailing periods."
        }
    }
}

public struct CustomDictionary: Codable, Identifiable, Equatable, Sendable {
    public static let defaultWorkID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    public static let defaultWork = CustomDictionary(
        id: defaultWorkID,
        name: "Work",
        entries: [:],
        linkedStyles: [.work]
    )

    public let id: UUID
    public var name: String
    public var entries: [String: String]
    public var linkedStyles: [DictationStyle]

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
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Untitled"
        self.entries = try container.decodeIfPresent([String: String].self, forKey: .entries) ?? [:]
        let rawStyles = try container.decodeIfPresent([DictationStyle].self, forKey: .linkedStyles) ?? []
        self.linkedStyles = Self.normalizedStyles(rawStyles)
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

public enum HardwareColorway: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto
    case studioCream
    case matteGraphite
    case fieldCobalt

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: "Auto"
        case .studioCream: "Studio Cream"
        case .matteGraphite: "Matte Graphite"
        case .fieldCobalt: "Field Cobalt"
        }
    }

    public var subtitle: String {
        switch self {
        case .auto: "Cream in Light, Graphite in Dark"
        case .studioCream: "Warm Braun matte & vermilion"
        case .matteGraphite: "Anodized dark slate & vermilion"
        case .fieldCobalt: "Industrial cobalt & studio amber"
        }
    }
}

public struct DictationConfig: Codable, Equatable, Sendable {
    public var transcriptionEngine: TranscriptionEngine
    public var provider: CleanupProvider
    public var model: String
    public var openAIServiceTier: OpenAIServiceTier
    public var reasoningEffort: ReasoningEffort
    public var enablePromptCache: Bool
    public var language: String
    public var vocabulary: [String: String]
    public var customDictionaries: [CustomDictionary]
    public var systemPrompt: String
    public var style: DictationStyle
    public var customInstructions: String
    public var colorway: HardwareColorway
    public var voiceIsolation: Bool
    public var hapticsEnabled: Bool
    public var saveHistory: Bool
    public var autoStartOnOpen: Bool
    public var fallbackToAppleOnDeviceCleanup: Bool

    public init(
        transcriptionEngine: TranscriptionEngine = .cohereNano,
        provider: CleanupProvider = .applePrivateCloud,
        model: String = CleanupProvider.applePrivateCloud.defaultModel,
        openAIServiceTier: OpenAIServiceTier = .fast,
        reasoningEffort: ReasoningEffort = .low,
        enablePromptCache: Bool = true,
        language: String = "en",
        vocabulary: [String: String] = ClearDictationConstants.defaultVocabulary,
        customDictionaries: [CustomDictionary] = [.defaultWork],
        systemPrompt: String = ClearDictationConstants.defaultSystemPrompt,
        style: DictationStyle = .naturalClean,
        customInstructions: String = "",
        colorway: HardwareColorway = .auto,
        voiceIsolation: Bool = true,
        hapticsEnabled: Bool = true,
        saveHistory: Bool = true,
        autoStartOnOpen: Bool = false,
        fallbackToAppleOnDeviceCleanup: Bool = false
    ) {
        self.transcriptionEngine = transcriptionEngine
        self.provider = provider
        self.model = model
        self.openAIServiceTier = openAIServiceTier
        self.reasoningEffort = reasoningEffort
        self.enablePromptCache = enablePromptCache
        self.language = language
        self.vocabulary = vocabulary
        self.customDictionaries = customDictionaries
        self.systemPrompt = systemPrompt
        self.style = style
        self.customInstructions = customInstructions
        self.colorway = colorway
        self.voiceIsolation = voiceIsolation
        self.hapticsEnabled = hapticsEnabled
        self.saveHistory = saveHistory
        self.autoStartOnOpen = autoStartOnOpen
        self.fallbackToAppleOnDeviceCleanup = fallbackToAppleOnDeviceCleanup
    }

    public static let `default` = DictationConfig()

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DictationConfig.default
        self.transcriptionEngine = try container.decodeIfPresent(TranscriptionEngine.self, forKey: .transcriptionEngine) ?? defaults.transcriptionEngine
        self.provider = try container.decodeIfPresent(CleanupProvider.self, forKey: .provider) ?? defaults.provider
        self.model = try container.decodeIfPresent(String.self, forKey: .model) ?? self.provider.defaultModel
        self.openAIServiceTier = try container.decodeIfPresent(OpenAIServiceTier.self, forKey: .openAIServiceTier) ?? defaults.openAIServiceTier
        self.reasoningEffort = try container.decodeIfPresent(ReasoningEffort.self, forKey: .reasoningEffort) ?? defaults.reasoningEffort
        self.enablePromptCache = try container.decodeIfPresent(Bool.self, forKey: .enablePromptCache) ?? defaults.enablePromptCache
        self.language = try container.decodeIfPresent(String.self, forKey: .language) ?? defaults.language
        self.vocabulary = try container.decodeIfPresent([String: String].self, forKey: .vocabulary) ?? defaults.vocabulary
        self.customDictionaries = try container.decodeIfPresent([CustomDictionary].self, forKey: .customDictionaries) ?? defaults.customDictionaries
        self.systemPrompt = try container.decodeIfPresent(String.self, forKey: .systemPrompt) ?? defaults.systemPrompt
        self.style = try container.decodeIfPresent(DictationStyle.self, forKey: .style) ?? defaults.style
        self.customInstructions = try container.decodeIfPresent(String.self, forKey: .customInstructions) ?? defaults.customInstructions
        self.colorway = try container.decodeIfPresent(HardwareColorway.self, forKey: .colorway) ?? defaults.colorway
        self.voiceIsolation = try container.decodeIfPresent(Bool.self, forKey: .voiceIsolation) ?? defaults.voiceIsolation
        self.hapticsEnabled = try container.decodeIfPresent(Bool.self, forKey: .hapticsEnabled) ?? defaults.hapticsEnabled
        self.saveHistory = try container.decodeIfPresent(Bool.self, forKey: .saveHistory) ?? defaults.saveHistory
        self.autoStartOnOpen = try container.decodeIfPresent(Bool.self, forKey: .autoStartOnOpen) ?? defaults.autoStartOnOpen
        self.fallbackToAppleOnDeviceCleanup = try container.decodeIfPresent(Bool.self, forKey: .fallbackToAppleOnDeviceCleanup) ?? defaults.fallbackToAppleOnDeviceCleanup
    }

    /// Returns the General dictionary merged with every custom dictionary linked to `targetStyle`.
    /// Linked style-specific dictionary entries override General entries on key collision.
    public func effectiveVocabulary(for targetStyle: DictationStyle) -> [String: String] {
        var merged = vocabulary
        for dictionary in customDictionaries where dictionary.linkedStyles.contains(targetStyle) {
            for (term, rule) in dictionary.entries {
                merged[term] = rule
            }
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
}

public struct APIKeys: Sendable, Equatable {
    public var openAI: String
    public var anthropic: String
    public var gemini: String

    public init(openAI: String = "", anthropic: String = "", gemini: String = "") {
        self.openAI = openAI
        self.anthropic = anthropic
        self.gemini = gemini
    }

    public func cleanupKey(for provider: CleanupProvider) -> String {
        switch provider {
        case .openAI: openAI
        case .anthropic: anthropic
        case .gemini: gemini
        case .applePrivateCloud, .appleIntelligence: ""
        }
    }

    public func isReady(for provider: CleanupProvider) -> Bool {
        if !provider.requiresAPIKey {
            return true
        }
        return !cleanupKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func isReady(for config: DictationConfig) -> Bool {
        isReady(for: config.provider)
    }

    public func missingKeyDescription(for config: DictationConfig) -> String? {
        isReady(for: config) ? nil : config.provider.displayName
    }
}

public struct DictationHistoryItem: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let rawTranscript: String
    public let cleanedText: String
    public let provider: CleanupProvider
    public let model: String
    public let transcriptionMs: Int
    public let cleanupMs: Int
    public let cachedInputTokens: Int?

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        rawTranscript: String,
        cleanedText: String,
        provider: CleanupProvider,
        model: String,
        transcriptionMs: Int,
        cleanupMs: Int,
        cachedInputTokens: Int? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.rawTranscript = rawTranscript
        self.cleanedText = cleanedText
        self.provider = provider
        self.model = model
        self.transcriptionMs = transcriptionMs
        self.cleanupMs = cleanupMs
        self.cachedInputTokens = cachedInputTokens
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

public struct DictationResult: Sendable, Equatable {
    public let rawTranscript: String
    public let cleanedText: String
    public let transcriptionMs: Int
    public let cleanupMs: Int
    public let cachedInputTokens: Int?
    public let usedOfflineFallback: Bool

    public init(
        rawTranscript: String,
        cleanedText: String,
        transcriptionMs: Int,
        cleanupMs: Int,
        cachedInputTokens: Int? = nil,
        usedOfflineFallback: Bool = false
    ) {
        self.rawTranscript = rawTranscript
        self.cleanedText = cleanedText
        self.transcriptionMs = transcriptionMs
        self.cleanupMs = cleanupMs
        self.cachedInputTokens = cachedInputTokens
        self.usedOfflineFallback = usedOfflineFallback
    }
}

public struct KeyCheckResult: Sendable, Equatable {
    public let isValid: Bool
    public let detail: String

    public init(isValid: Bool, detail: String) {
        self.isValid = isValid
        self.detail = detail
    }
}
