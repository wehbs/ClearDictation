# ClearDictation (iOS 27+ Voice Dictation Keyboard)

Voice-first iOS custom keyboard (`ClearDictationKeyboard`) + SwiftUI companion app (`ClearDictation`) + shared Swift package (`ClearDictationKit`).

## Architecture
- **Deployment Target:** iOS 27.0 (`Xcode 27.2`), Team ID `2JRPLKN666`
- **Bundle IDs:** `wehbellc.ClearDictation` (app), `wehbellc.ClearDictation.Keyboard` (keyboard extension)
- **App Group:** `group.wehbellc.ClearDictation`
- **Project Generator:** `xcodegen generate` from `project.yml` (includes `ClearDictation.xctestplan` running `ClearDictationKitTests` + `ClearDictationTests` on iOS Simulator)
- **In-Keyboard Mic Capture:** Invisible `2×2 px` `WKWebView` (`WKUIDelegate` granting `.microphone`) using `getUserMedia` + `AudioWorkletNode` with anti-aliased boxcar 16 kHz mono PCM downsampling streamed via `WKScriptMessageHandler` to Swift WAV writer — avoids app-switching on iOS 27+.
- **Pipeline:**
  1. **On-Device Speech-to-Text:** Cohere Transcribe 2.0 Nano (357 MB LUT6/INT8 Core ML Neural Engine model stored in the App Group container) or built-in Apple Speech (`SpeechAnalyzer` + `SpeechTranscriber`), with local silence-energy gating (`AudioWAVWriter.analyzeEnergy`). Strict engine fidelity: Apple Speech runs only when explicitly selected in Settings, never as an automatic fallback for Cohere Nano.
  2. **Cleanup & Cloud Modes (On-Device / Apple-native `$0` default + optional ChatGPT or BYOK OpenAI Fast — text-only, zero audio upload):**
     - **Clear Local** (`LFM3-1.7B` on Apple Neural Engine, 100% offline English cleanup; voice snippets are inserted by code through `SnippetStandIns`, so the model never sees them; dictionary terms and spoken addresses win over triggers, live text pauses at the first snippet except plain word swaps like “okay” → “ok”, and a snippet the cleaned text still says to drop stays as the spoken words)
     - **Snippets are inserted exactly as saved in every style and mode.** `very casual` lowercases only what was said (`VeryCasualStyler`, or `SnippetStandIns` for Clear Local); a saved final period is dropped only before the speaker's own punctuation.
     - **Apple Private Cloud** (iOS 27+, `PrivateCloudComputeLanguageModel`, `com.apple.developer.private-cloud-compute` entitlement, plain-text output + single-use `LanguageModelSession.prewarm(promptPrefix:)` triggered on active recording start, captures cached input token telemetry)
     - **Apple On-Device** (`SystemLanguageModel`, 100% offline, ~3B)
     - **ChatGPT** (optional Sign in with ChatGPT, `gpt-6.2-sol`, Standard tier, low reasoning, streaming text after local STT, `store: false`). The companion app authorizes with PKCE and verifies identity and model access. `ChatGPTSessionStore` shares a renewable plan session with the keyboard in a separate Keychain item. ChatGPT never falls back to API billing.
     - **OpenAI Fast** (optional BYOK, `gpt-6.2-sol`, `service_tier: "fast"`, `reasoning.effort: "low"`, explicit 30m developer-block prompt caching, `store: false`, streaming text cleanup after on-device STT — zero audio upload)
     - **Off** (raw on-device speech-to-text, zero LLM rewrite)
     - An optional OpenAI API key is stored in the shared App Group Keychain (`$(AppIdentifierPrefix)wehbellc.ClearDictation`) via `SharedKeychain` in companion Settings only, with zero external purchase/billing links.
     - Offline/transient Private Cloud, ChatGPT and OpenAI Fast failures fall back cleanly to the raw local transcript (or Apple On-Device cleanup when `fallbackToAppleOnDeviceCleanup` is enabled); PCC safety guardrail refusals automatically retry with Clear Local for English when installed, then with Apple On-Device's `.permissiveContentTransformations` mode when available. BYOK configuration errors (missing/invalid API key, quota reached) surface clearly without silent fallback.
  3. **Extraction & Insertion:** Plain-text normalization (Apple Private Cloud) or structured `@Generable` output normalization (Apple On-Device) + direct `textDocumentProxy.insertText(...)` (or `HeldDictation` fallback if the host field lost focus).

## Shared Public API Contract (`ClearDictationKit`)

All targets depend on `ClearDictationKit` and use these core public types:

```swift
public enum ClearDictationConstants {
    public static let appGroupID = "group.wehbellc.ClearDictation"
    public static let keychainService = "wehbellc.ClearDictation.keys"
    public static let keychainAccessGroupSuffix = "wehbellc.ClearDictation"
    public static let applePrivateCloudSystemPrompt: String
    public static let appleOnDeviceSystemPrompt: String
    public static let openAISystemPrompt: String
    public static func systemPrompt(for provider: CleanupProvider) -> String
    public static let defaultVocabulary: [String: String]
}

public enum CleanupProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case applePrivateCloud, localCleanup, appleIntelligence, chatGPT, openAIFast, off
    public var id: String { rawValue }
    public var isOpenAI: Bool { ... }
    public var requiresOpenAIAPIKey: Bool { ... }
    public var supportsOfflineFallback: Bool { ... }
    public var displayName: String { ... }
    public var subtitle: String { ... }
}

public enum TranscriptionEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    case cohereNano, appleSpeech
    public var id: String { rawValue }
    public var shortName: String { ... }
    public var subtitle: String { ... }
}

public enum DictationLanguage: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto = "auto", english = "en", spanish = "es"
    public var id: String { rawValue }
    public var displayName: String { ... }
    public var shortLabel: String { ... }
    public static func resolved(from code: String) -> DictationLanguage
}

public enum DictationStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    case naturalClean, conciseChat, polishedEmail, veryCasual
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

public struct DictationSnippet: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var trigger: String
    public var expansion: String
}

public enum KeepMicReadyDuration: String, Codable, CaseIterable, Sendable, Identifiable {
    case off, oneMinute, twoMinutes, fiveMinutes, whileOpen
}

public struct DictationConfig: Codable, Equatable, Sendable {
    public var transcriptionEngine: TranscriptionEngine
    public var provider: CleanupProvider
    public var lastActiveProvider: CleanupProvider
    public var language: String
    public var rememberedAutoLanguage: Bool
    public var vocabulary: [String: String]
    public var customDictionaries: [CustomDictionary]
    public var snippets: [DictationSnippet]
    public var style: DictationStyle
    public var customInstructions: String
    public var customInstructionsEnabled: Bool
    public var numbersAsDigits: Bool
    public var useBulletPoints: Bool
    public var hapticsEnabled: Bool
    public var saveHistory: Bool
    public var autoStartOnOpen: Bool
    public var keepMicReady: KeepMicReadyDuration
    public var fallbackToAppleOnDeviceCleanup: Bool
    public static let `default`: DictationConfig
    public func effectiveVocabulary(for targetStyle: DictationStyle) -> [String: String]
    public var effectiveVocabulary: [String: String] { ... }
    public func linkedDictionaries(for targetStyle: DictationStyle) -> [CustomDictionary]
    public var totalVocabularyCount: Int { ... }
}

public enum ClearDictationPalette {
    public struct RGBA: Equatable, Sendable { ... }
    // Shared grayscale dark & light RGBA color tokens (no SwiftUI/UIKit dependency)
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

public enum CleanupOutcome: String, Codable, Equatable, Sendable {
    case cleaned, off, onDeviceFallback, rawFallback
}

public enum CleanupFallbackReason: String, Codable, Equatable, Sendable {
    case offline, quotaLimitReached, unavailable, guardrailRefusal, timeout, emptyResponse, invalidOutput, error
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
}

public final class DictationSettingsStore: @unchecked Sendable {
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
    case emptyAudio
    case emptyTranscript
}

public struct DictationPipeline: Sendable {
    public typealias LocalTranscriber = @Sendable (URL, DictationConfig) async throws -> String
    public typealias LocalTranscriberWithEngine = @Sendable (URL, DictationConfig) async throws -> LocalTranscriptionOutput
    public typealias LocalCleaner = @Sendable (String, DictationConfig) async throws -> String
    public typealias LocalCleanupCleaner = @Sendable (String, DictationConfig) async throws -> String
    public typealias PrivateCloudCleaner = @Sendable (String, DictationConfig) async throws -> String
    public typealias OpenAICleaner = @Sendable (String, DictationConfig) async throws -> (text: String, cachedTokens: Int?)

    public init()
    public func cleanupTranscript(_ rawTranscript: String, config: DictationConfig, cursorContext: CursorContext? = nil) async throws -> (text: String, cachedTokens: Int?)
    public func run(
        wavURL: URL,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        onStage: (@Sendable (PipelineStage) -> Void)? = nil,
        onPartialCleanup: (@Sendable (String) -> Void)? = nil,
        onStreamingReset: (@Sendable () -> Void)? = nil,
        localTranscriber: LocalTranscriber? = nil,
        localTranscriberWithEngine: LocalTranscriberWithEngine? = nil,
        localCleaner: LocalCleaner? = nil,
        localCleanupCleaner: LocalCleanupCleaner? = nil,
        beforeLocalCleanupLoad: (@Sendable () async -> Void)? = nil,
        onLocalCleanupLoadingChanged: (@Sendable (Bool) -> Void)? = nil,
        privateCloudCleaner: PrivateCloudCleaner? = nil,
        openAICleaner: OpenAICleaner? = nil
    ) async throws -> DictationResult
}
```

On-device & cloud modules in `ClearDictationKit/Sources/ClearDictationKit/`:
- `OnDevice/AppleOnDeviceTranscriber` (`SpeechAnalyzer` + `SpeechTranscriber`, with `AppleSpeechLiveSession` real-time PCM streaming and `releaseRetainedModels()`)
- `OnDevice/ApplePrivateCloudCleaner` (`PrivateCloudComputeLanguageModel`)
- `OnDevice/AppleOnDeviceCleaner` (`SystemLanguageModel`)
- `OnDevice/CohereNano*` (`CohereNanoModelStore`, `CohereNanoInstaller`, `CohereNanoRuntime`, `CohereNanoFrontend`, `CohereNanoArchive`, `CohereNanoLoadGuard`, `CohereNanoLiveChunker`)
- `SharedKeychain` (shared App Group Keychain for separate ChatGPT sessions and optional BYOK OpenAI API key)
- `Cloud/OpenAIResponsesClient` (streaming OpenAI Responses API client for `gpt-6.2-sol` Standard or Fast text cleanup, explicit prompt caching, and API key validation)

## UI Design Iteration
- Review early UI concepts on the simulator at the default text size. Once Shamir approves a direction, check the full Dynamic Type range, including accessibility sizes. Test other sizes earlier only when requested or when fixing a text-scaling issue.
- Keep the app surfaces, waveform and icon grayscale. Preserve iOS system colors for controls and status feedback, including green switches and red destructive actions. Check swipe actions against the app's white accent.
- Keep the keyboard globe key in its native position across iPhone Duo poses. Size the symbol independently of the key frame, spacing, and touch target.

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
- **Version Train Guard (mirrors Cow Money):** `ci_scripts/ci_post_clone.sh` runs `python3 Scripts/check-marketing-version.py --check-app-store` right after cloning on both workflows to verify `MARKETING_VERSION` matches across `project.yml` and all `ClearDictation.xcodeproj` targets (`ITMS-90362`) and is strictly greater than the live App Store version (`ITMS-90186` / `ITMS-90062`). Whenever an App Store version is approved or released, bump `MARKETING_VERSION` in `project.yml`, run `xcodegen generate`, and commit `ClearDictation.xcodeproj` before merging follow-up PRs.
- **Release Notes Script:** `ci_scripts/ci_post_xcodebuild.sh` writes the last 3 non-merge commit subjects into `TestFlight/WhatToTest.en-US.txt` on App Store-signed archive runs.
- **Build Numbers:** Managed automatically by Xcode Cloud (resumed at `23` after manual Build `22`).
- **Generated Project:** Because Xcode Cloud builds `ClearDictation.xcodeproj` directly (no XcodeGen install in `ci_post_clone.sh`), regenerate and commit `ClearDictation.xcodeproj` whenever `project.yml` changes.

