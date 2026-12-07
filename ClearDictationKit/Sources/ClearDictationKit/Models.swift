import Foundation

public enum CleanupProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case openAI
    case anthropic
    case gemini

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Google Gemini"
        }
    }

    public var defaultModel: String {
        switch self {
        case .openAI: "gpt-6.2-sol"
        case .anthropic: "claude-haiku-5-5"
        case .gemini: "gemini-4-hydrogen"
        }
    }
}

public enum TranscriptionEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    case groqWhisper
    case openAITranscribe
    case appleSpeech
    case cohereNano
    case geminiTranscribe
    case geminiNativeAudio

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .groqWhisper: "Groq Whisper + Cleanup LLM"
        case .openAITranscribe: "OpenAI 1-Key (gpt-transcribe)"
        case .appleSpeech: "On-Device Apple Speech + Cleanup"
        case .cohereNano: "On-Device Cohere Nano + Cleanup"
        case .geminiTranscribe: "Gemini 3.5 Transcribe (1-Hop)"
        case .geminiNativeAudio: "Gemini 4 Hydrogen (1-Hop Audio)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .groqWhisper: "GROQ V3"
        case .openAITranscribe: "GPT-TRANSCRIBE"
        case .appleSpeech: "APPLE LOCAL"
        case .cohereNano: "COHERE NANO"
        case .geminiTranscribe: "1-HOP SMART"
        case .geminiNativeAudio: "1-HOP AUDIO"
        }
    }

    public var subtitle: String {
        switch self {
        case .groqWhisper: "2 keys · Groq Whisper v3 STT + your selected cleanup model"
        case .openAITranscribe: "1 OpenAI key · gpt-transcribe + GPT-6.2 Sol / Terra cleanup"
        case .appleSpeech: "1 key · On-device iOS 26 Apple Speech (0 MB) + cloud cleanup · offline fallback"
        case .cohereNano: "1 key · On-device Cohere Transcribe 2.0 Nano (ANE) + cloud cleanup · offline fallback"
        case .geminiTranscribe: "1 Google key · Fastest & cheapest (built-in Smart cleanup + lexicon)"
        case .geminiNativeAudio: "1 Google key · Raw audio + full Style presets & custom instructions"
        }
    }

    public var isSingleHop: Bool {
        self == .geminiTranscribe || self == .geminiNativeAudio
    }

    public var isOnDeviceSTT: Bool {
        self == .appleSpeech || self == .cohereNano
    }

    public var supportsStylePresets: Bool {
        self != .geminiTranscribe
    }

    public var requiresGroqKey: Bool {
        self == .groqWhisper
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

public enum DictationStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    case naturalClean
    case conciseChat
    case polishedEmail
    case veryCasual

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .naturalClean: "Natural Clean"
        case .conciseChat: "Concise Chat"
        case .polishedEmail: "Polished Email"
        case .veryCasual: "very casual"
        }
    }

    public var subtitle: String {
        switch self {
        case .naturalClean: "Self-corrections, filler removal & clean punctuation"
        case .conciseChat: "Tight, conversational phrasing for Messages & Slack"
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
        case .polishedEmail:
            "Use clear paragraph breaks, crisp grammar, and polished punctuation suited for professional email or notes while keeping the speaker's natural voice."
        case .veryCasual:
            "Write in a very casual texting style: use lowercase at the start of sentences unless it is a proper noun or 'I', keep question marks, and omit trailing periods."
        }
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
    public var systemPrompt: String
    public var style: DictationStyle
    public var customInstructions: String
    public var colorway: HardwareColorway
    public var voiceIsolation: Bool
    public var hapticsEnabled: Bool
    public var saveHistory: Bool

    public init(
        transcriptionEngine: TranscriptionEngine = .groqWhisper,
        provider: CleanupProvider = .openAI,
        model: String = "gpt-6.1-sol",
        openAIServiceTier: OpenAIServiceTier = .fast,
        reasoningEffort: ReasoningEffort = .medium,
        enablePromptCache: Bool = true,
        language: String = "en",
        vocabulary: [String: String] = ClearDictationConstants.defaultVocabulary,
        systemPrompt: String = ClearDictationConstants.defaultSystemPrompt,
        style: DictationStyle = .naturalClean,
        customInstructions: String = "",
        colorway: HardwareColorway = .auto,
        voiceIsolation: Bool = true,
        hapticsEnabled: Bool = true,
        saveHistory: Bool = true
    ) {
        self.transcriptionEngine = transcriptionEngine
        self.provider = provider
        self.model = model
        self.openAIServiceTier = openAIServiceTier
        self.reasoningEffort = reasoningEffort
        self.enablePromptCache = enablePromptCache
        self.language = language
        self.vocabulary = vocabulary
        self.systemPrompt = systemPrompt
        self.style = style
        self.customInstructions = customInstructions
        self.colorway = colorway
        self.voiceIsolation = voiceIsolation
        self.hapticsEnabled = hapticsEnabled
        self.saveHistory = saveHistory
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
        self.systemPrompt = try container.decodeIfPresent(String.self, forKey: .systemPrompt) ?? defaults.systemPrompt
        self.style = try container.decodeIfPresent(DictationStyle.self, forKey: .style) ?? defaults.style
        self.customInstructions = try container.decodeIfPresent(String.self, forKey: .customInstructions) ?? defaults.customInstructions
        self.colorway = try container.decodeIfPresent(HardwareColorway.self, forKey: .colorway) ?? defaults.colorway
        self.voiceIsolation = try container.decodeIfPresent(Bool.self, forKey: .voiceIsolation) ?? defaults.voiceIsolation
        self.hapticsEnabled = try container.decodeIfPresent(Bool.self, forKey: .hapticsEnabled) ?? defaults.hapticsEnabled
        self.saveHistory = try container.decodeIfPresent(Bool.self, forKey: .saveHistory) ?? defaults.saveHistory
    }
}

public struct APIKeys: Sendable, Equatable {
    public var groq: String
    public var openAI: String
    public var anthropic: String
    public var gemini: String

    public init(groq: String = "", openAI: String = "", anthropic: String = "", gemini: String = "") {
        self.groq = groq
        self.openAI = openAI
        self.anthropic = anthropic
        self.gemini = gemini
    }

    public func cleanupKey(for provider: CleanupProvider) -> String {
        switch provider {
        case .openAI: openAI
        case .anthropic: anthropic
        case .gemini: gemini
        }
    }

    public func isReady(for provider: CleanupProvider) -> Bool {
        !groq.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !cleanupKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func isReady(for config: DictationConfig) -> Bool {
        let hasGroq = !groq.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasOpenAI = !openAI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasGemini = !gemini.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasCleanup = !cleanupKey(for: config.provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        switch config.transcriptionEngine {
        case .groqWhisper:
            return hasGroq && hasCleanup
        case .openAITranscribe:
            return hasOpenAI && hasCleanup
        case .appleSpeech, .cohereNano:
            return hasCleanup
        case .geminiTranscribe, .geminiNativeAudio:
            return hasGemini
        }
    }

    public func missingKeyDescription(for config: DictationConfig) -> String? {
        guard !isReady(for: config) else { return nil }
        switch config.transcriptionEngine {
        case .groqWhisper:
            return "Groq & \(config.provider.displayName)"
        case .openAITranscribe:
            if config.provider == .openAI {
                return "OpenAI"
            }
            return "OpenAI & \(config.provider.displayName)"
        case .appleSpeech, .cohereNano:
            return config.provider.displayName
        case .geminiTranscribe, .geminiNativeAudio:
            return "Google Gemini"
        }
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
