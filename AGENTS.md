# ClearDictation (iOS 27+ Voice Dictation Keyboard)

Voice-first iOS custom keyboard (`ClearDictationKeyboard`) + SwiftUI companion app (`ClearDictation`) + shared Swift package (`ClearDictationKit`).

## Architecture
- **Deployment Target:** iOS 27.0 (`Xcode 27.2`), Team ID `2JRPLKN666`
- **Bundle IDs:** `wehbellc.ClearDictation` (app), `wehbellc.ClearDictation.Keyboard` (keyboard extension)
- **App Group:** `group.wehbellc.ClearDictation`
- **Keychain Service:** `wehbellc.ClearDictation.secrets` (`AfterFirstUnlockThisDeviceOnly` on iOS, Access Group `$(AppIdentifierPrefix)wehbellc.ClearDictation` when signed; graceful fallback without access group on unsigned simulator builds)
- **Project Generator:** `xcodegen generate` from `project.yml` (includes `ClearDictation.xctestplan` running `ClearDictationKitTests` + `ClearDictationTests` on iOS Simulator)
- **In-Keyboard Mic Capture:** Invisible `2×2 px` `WKWebView` (`WKUIDelegate` granting `.microphone`) using `getUserMedia` + `AudioWorkletNode` with anti-aliased boxcar 16 kHz mono PCM downsampling streamed via `WKScriptMessageHandler` to Swift WAV writer — avoids app-switching on iOS 27+.
- **Pipeline:**
  1. **On-Device Speech-to-Text:** Cohere Transcribe 2.0 Nano (418 MB Core ML Neural Engine model stored in the App Group container) or built-in Apple Speech (`SpeechAnalyzer` + `SpeechTranscriber`), with local silence-energy gating (`AudioWAVWriter.analyzeEnergy`).
  2. **Cleanup LLM:**
     - **Apple Private Cloud** (default, iOS 27+, `PrivateCloudComputeLanguageModel`, 0 API keys, `com.apple.developer.private-cloud-compute` entitlement, plain-text output + single-use `LanguageModelSession.prewarm(promptPrefix:)` triggered on active recording start, captures cached input token telemetry)
     - **Apple On-Device** (`SystemLanguageModel`, 0 API keys, 100% offline, ~3B)
     - **Cloud BYOK:** OpenAI Responses API (`gpt-6.2-sol`, `service_tier=fast`, `reasoning.effort=low`, `store=false`, dynamic prompt cache key), Anthropic (`claude-haiku-5-5` default; `claude-sonnet-5-5` falls back once to `claude-sonnet-5` on transient error/truncation; adaptive thinking gated to Claude 4.5+/5+), or Google Gemini (`gemini-4-hydrogen`).
     - Offline/transient cloud or Private Cloud failures fall back cleanly to the raw local transcript (or optionally Apple On-Device cleanup when `fallbackToAppleOnDeviceCleanup` is enabled).
  3. **Extraction & Insertion:** `<output>...</output>` extraction (cloud providers), plain-text normalization (Apple Private Cloud), or structured `@Generable` output normalization (Apple On-Device) + direct `textDocumentProxy.insertText(...)` (or `HeldDictation` fallback if the host field lost focus).

## Shared Public API Contract (`ClearDictationKit`)

All targets depend on `ClearDictationKit` and use these core public types:

```swift
public enum ClearDictationConstants {
    public static let appGroupID = "group.wehbellc.ClearDictation"
    public static let keychainService = "wehbellc.ClearDictation.secrets"
    public static let defaultSystemPrompt: String
    public static let applePrivateCloudSystemPrompt: String
    public static let appleOnDeviceSystemPrompt: String
    public static func systemPrompt(for provider: CleanupProvider) -> String
    public static let defaultVocabulary: [String: String]
}

public enum CleanupProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case applePrivateCloud, appleIntelligence, openAI, anthropic, gemini
    public var id: String { rawValue }
    public var displayName: String { ... }
    public var defaultModel: String { ... }
    public var isAppleManaged: Bool { ... }
    public var requiresAPIKey: Bool { ... }
}

public enum TranscriptionEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    case cohereNano, appleSpeech
    public var id: String { rawValue }
    public var shortName: String { ... }
    public var subtitle: String { ... }
}

public enum ReasoningEffort: String, Codable, CaseIterable, Sendable, Identifiable {
    case low, medium, high
    public var id: String { rawValue }
    public var displayName: String { ... }
}

public enum OpenAIServiceTier: String, Codable, CaseIterable, Sendable, Identifiable {
    case fast, standard
    public var id: String { rawValue }
    public var displayName: String { ... }
}

public enum DictationLanguage: String, Codable, CaseIterable, Sendable, Identifiable {
    case english = "en", spanish = "es"
    public var id: String { rawValue }
    public var displayName: String { ... }
    public static func resolved(from code: String) -> DictationLanguage
}

public enum DictationStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    case naturalClean, conciseChat, work, polishedEmail, veryCasual
    public var id: String { rawValue }
    public var displayName: String { ... }
    public var subtitle: String { ... }
    public var instruction: String? { ... }
}

public struct CustomDictionary: Codable, Identifiable, Equatable, Sendable {
    public static let defaultWorkID: UUID
    public static let defaultWork: CustomDictionary
    public let id: UUID
    public var name: String
    public var entries: [String: String]
    public var linkedStyles: [DictationStyle]
    public var linkedStylesSummary: String { ... }
    public static func normalizedStyles(_ styles: [DictationStyle]) -> [DictationStyle]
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
    public var style: DictationStyle
    public var customInstructions: String
    public var voiceIsolation: Bool
    public var hapticsEnabled: Bool
    public var saveHistory: Bool
    public var autoStartOnOpen: Bool
    public var fallbackToAppleOnDeviceCleanup: Bool
    public static let `default`: DictationConfig
    public func effectiveVocabulary(for targetStyle: DictationStyle) -> [String: String]
    public var effectiveVocabulary: [String: String] { ... }
    public func linkedDictionaries(for targetStyle: DictationStyle) -> [CustomDictionary]
    public var totalVocabularyCount: Int { ... }
}

public enum ClearDictationPalette {
    public struct RGBA: Equatable, Sendable { ... }
    // Shared cool-neutral dark & light RGBA color tokens (no SwiftUI/UIKit dependency)
}

public struct APIKeys: Sendable, Equatable {
    public var openAI: String
    public var anthropic: String
    public var gemini: String
    public init(openAI: String = "", anthropic: String = "", gemini: String = "")
    public func cleanupKey(for provider: CleanupProvider) -> String
    public func isReady(for provider: CleanupProvider) -> Bool
    public func isReady(for config: DictationConfig) -> Bool
    public func missingKeyDescription(for config: DictationConfig) -> String?
}

public struct DictationHistoryItem: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let rawTranscript: String
    public let cleanedText: String
    public let transcriptionEngine: TranscriptionEngine?
    public let provider: CleanupProvider
    public let model: String
    public let transcriptionMs: Int
    public let cleanupMs: Int
    public let cachedInputTokens: Int?
}

public struct LocalTranscriptionOutput: Sendable, Equatable {
    public let text: String
    public let engine: TranscriptionEngine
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
    public let transcriptionEngine: TranscriptionEngine?
    public let transcriptionMs: Int
    public let cleanupMs: Int
    public let cachedInputTokens: Int?
    public let usedOfflineFallback: Bool
}

public struct KeyCheckResult: Sendable, Equatable {
    public let isValid: Bool
    public let detail: String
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
    public func deleteHistoryItem(id: UUID)
    public func clearHistory()
    public func loadHeldDictation() -> HeldDictation?
    @discardableResult public func saveHeldDictation(_ text: String) -> HeldDictation
    public func clearHeldDictation()
}

public final class AudioWAVWriter: @unchecked Sendable {
    public let url: URL
    public let sampleRate: Double
    public init(url: URL, sampleRate: Double) throws
    public func append(pcm16Data: Data)
    public func finish() -> (frames: Int64, durationSeconds: Double)
    public func discard()
    public static func analyzeEnergy(wavData: Data) -> AudioEnergyMetrics
    public static func analyzeEnergy(at url: URL) throws -> AudioEnergyMetrics
}

public enum OutputExtractor {
    public static func extract(from raw: String) -> String
}

public enum DictationPipelineError: LocalizedError, Equatable, Sendable {
    case missingCleanupKey(CleanupProvider)
    case emptyAudio
    case emptyTranscript
    case httpError(stage: String, statusCode: Int, message: String)
    case invalidResponse(stage: String)
}

public struct DictationPipeline: Sendable {
    public typealias LocalTranscriber = @Sendable (URL, DictationConfig) async throws -> String
    public typealias LocalCleaner = @Sendable (String, DictationConfig) async throws -> String
    public typealias PrivateCloudCleaner = @Sendable (String, DictationConfig) async throws -> String

    public init(session: URLSession = .shared)
    public func cleanupTranscript(_ rawTranscript: String, config: DictationConfig, apiKey: String) async throws -> (text: String, cachedTokens: Int?)
    public func verifyCleanupKey(provider: CleanupProvider, apiKey: String) async -> KeyCheckResult
    public func run(
        wavURL: URL,
        config: DictationConfig,
        keys: APIKeys,
        onStage: (@Sendable (PipelineStage) -> Void)? = nil,
        localTranscriber: LocalTranscriber? = nil,
        localCleaner: LocalCleaner? = nil,
        privateCloudCleaner: PrivateCloudCleaner? = nil
    ) async throws -> DictationResult
}
```

On-device modules in `ClearDictationKit/Sources/ClearDictationKit/OnDevice/`:
- `AppleOnDeviceTranscriber` (`SpeechAnalyzer` + `SpeechTranscriber`, with `releaseRetainedModels()`)
- `ApplePrivateCloudCleaner` (`PrivateCloudComputeLanguageModel`)
- `AppleOnDeviceCleaner` (`SystemLanguageModel`)
- `CohereNanoModelStore`, `CohereNanoInstaller`, `CohereNanoRuntime`, `CohereNanoFrontend`, `CohereNanoArchive`, `CohereNanoLoadGuard`

## Build & Verify
```sh
xcodegen generate
swift test --package-path ClearDictationKit
xcodebuild -project ClearDictation.xcodeproj -scheme ClearDictation -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -quiet build
```

## Xcode Cloud & TestFlight CI
- **Product:** `ClearDictation` (`ciProduct` `3d7cce86-3586-4be0-9ef9-da2640758e01`, App Store Connect ID `6843825770`, repo `wehbs/ClearDictation`).
- **Workflows (mirrors Span):**
  - **`Default`** (`main` pushes/merges, auto-cancel, clean build, Latest Release Xcode & macOS): runs `ClearDictation - iOS` (`ClearDictation` test plan on `iPhone 18 Pro`, required to pass) → `Archive - iOS` (`APP_STORE_ELIGIBLE`, required to pass) → **TestFlight Internal Testing** (`Internal Testers`).
  - **`Pull Requests`** (PRs into `main`, auto-cancel, clean build): runs `ClearDictation - iOS` (`ClearDictation` test plan, required to pass) only — no archive or TestFlight upload.
- **Release Notes Script:** `ci_scripts/ci_post_xcodebuild.sh` writes the last 3 non-merge commit subjects into `TestFlight/WhatToTest.en-US.txt` on App Store-signed archive runs.
- **Build Numbers:** Managed automatically by Xcode Cloud (resumed at `23` after manual Build `22`).
- **Generated Project:** Because Xcode Cloud builds `ClearDictation.xcodeproj` directly (no `ci_post_clone.sh` / XcodeGen install), regenerate and commit `ClearDictation.xcodeproj` whenever `project.yml` changes.

