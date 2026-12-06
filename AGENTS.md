# ClearDictation (iOS 26+ Voice Dictation Keyboard)

Voice-first iOS custom keyboard (`ClearDictationKeyboard`) + SwiftUI companion app (`ClearDictation`) + shared Swift package (`ClearDictationKit`).

## Architecture
- **Deployment Target:** iOS 26.0 (`Xcode 27.2`), Team ID `2JRPLKN666`
- **Bundle IDs:** `wehbellc.ClearDictation` (app), `wehbellc.ClearDictation.Keyboard` (keyboard extension)
- **App Group:** `group.wehbellc.ClearDictation`
- **Keychain Service:** `wehbellc.ClearDictation.secrets` (Access Group `$(AppIdentifierPrefix)wehbellc.ClearDictation` when signed; graceful fallback without access group on unsigned simulator builds)
- **Project Generator:** `xcodegen generate` from `project.yml`
- **In-Keyboard Mic Capture:** Invisible `2×2 px` `WKWebView` (`WKUIDelegate` granting `.microphone`) using `getUserMedia` + Web Audio 16-bit mono PCM streamed via `WKScriptMessageHandler` to Swift WAV writer — avoids app-switching on iOS 26+.
- **Pipeline:**
  1. Groq Whisper (`POST https://api.groq.com/openai/v1/audio/transcriptions`, `whisper-large-v3`, `language=en`, `temperature=0`)
  2. Cleanup LLM (default: OpenAI Responses API `gpt-6.1-sol`, `service_tier=fast`, `reasoning.effort=medium`, `store=false`, explicit prompt caching; alternatives: Anthropic `claude-sonnet-5-5` with 5-min cache & `claude-sonnet-5` fallback, or Google Gemini)
  3. `<output>...</output>` extraction + direct `textDocumentProxy.insertText(...)`

## Shared Public API Contract (`ClearDictationKit`)

All targets depend on `ClearDictationKit` and use these exact public types:

```swift
public enum ClearDictationConstants {
    public static let appGroupID = "group.wehbellc.ClearDictation"
    public static let keychainService = "wehbellc.ClearDictation.secrets"
    public static let defaultSystemPrompt: String
    public static let defaultVocabulary: [String: String]
}

public enum CleanupProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case openAI, anthropic, gemini
    public var id: String { rawValue }
    public var displayName: String { ... }
    public var defaultModel: String { ... }
}

public enum ReasoningEffort: String, Codable, CaseIterable, Sendable, Identifiable {
    case low, medium, high
    public var id: String { rawValue }
}

public enum OpenAIServiceTier: String, Codable, CaseIterable, Sendable, Identifiable {
    case fast, standard
    public var id: String { rawValue }
}

public struct DictationConfig: Codable, Equatable, Sendable {
    public var provider: CleanupProvider
    public var model: String
    public var openAIServiceTier: OpenAIServiceTier
    public var reasoningEffort: ReasoningEffort
    public var enablePromptCache: Bool
    public var language: String
    public var vocabulary: [String: String]
    public var systemPrompt: String
    public var voiceIsolation: Bool
    public var hapticsEnabled: Bool
    public static let `default`: DictationConfig
}

public struct APIKeys: Sendable, Equatable {
    public var groq: String
    public var openAI: String
    public var anthropic: String
    public var gemini: String
    public init(groq: String = "", openAI: String = "", anthropic: String = "", gemini: String = "")
    public func cleanupKey(for provider: CleanupProvider) -> String
    public func isReady(for provider: CleanupProvider) -> Bool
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
}

public struct HeldDictation: Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let createdAt: Date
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
}

public final class SharedKeychain: Sendable {
    public static let shared: SharedKeychain
    public init(service: String = ClearDictationConstants.keychainService, accessGroup: String? = nil)
    public func loadKeys() -> APIKeys
    public func saveKeys(_ keys: APIKeys) throws
}

public final class DictationSettingsStore: Sendable {
    public static let shared: DictationSettingsStore
    public init(suiteName: String? = ClearDictationConstants.appGroupID)
    public func loadConfig() -> DictationConfig
    public func saveConfig(_ config: DictationConfig)
    public func loadHistory() -> [DictationHistoryItem]
    public func appendHistory(_ item: DictationHistoryItem)
    public func clearHistory()
    public func loadHeldDictation() -> HeldDictation?
    public func saveHeldDictation(_ text: String)
    public func clearHeldDictation()
}

public final class AudioWAVWriter: @unchecked Sendable {
    public let url: URL
    public let sampleRate: Double
    public init(url: URL, sampleRate: Double) throws
    public func append(pcm16Data: Data)
    public func finish() -> (frames: Int64, durationSeconds: Double)
    public func discard()
}

public enum OutputExtractor {
    public static func extract(from raw: String) -> String
}

public enum DictationPipelineError: LocalizedError, Equatable, Sendable {
    case missingGroqKey
    case missingCleanupKey(CleanupProvider)
    case emptyAudio
    case emptyTranscript
    case httpError(stage: String, statusCode: Int, message: String)
    case invalidResponse(stage: String)
}

public struct DictationPipeline: Sendable {
    public init(session: URLSession = .shared)
    public func transcribeAudio(wavURL: URL, config: DictationConfig, groqAPIKey: String) async throws -> String
    public func cleanupTranscript(_ rawTranscript: String, config: DictationConfig, apiKey: String) async throws -> (text: String, cachedTokens: Int?)
    public func run(
        wavURL: URL,
        config: DictationConfig,
        keys: APIKeys,
        onStage: (@Sendable (PipelineStage) -> Void)? = nil
    ) async throws -> DictationResult
}
```

## Build & Verify
```sh
xcodegen generate
swift test --package-path ClearDictationKit
xcodebuild -project ClearDictation.xcodeproj -scheme ClearDictation -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -quiet build
```
