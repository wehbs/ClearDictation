# ClearDictation

A voice-first iOS custom keyboard and SwiftUI companion app that transcribes speech on-device and cleans it up with Apple Foundation Models — no accounts, subscriptions, or third-party API keys.

## Features

- **In-keyboard microphone capture:** Records directly inside the keyboard extension without app-switching via an invisible `WKWebView` audio worklet streaming 16 kHz mono PCM into Swift.
- **100% on-device speech-to-text:**
  - **Cohere Transcribe 2.0 Nano** — 418 MB quantized Core ML bundle running on the Apple Neural Engine (downloaded on demand into the shared App Group container).
  - **Apple Speech** — built-in `SpeechAnalyzer` + `SpeechTranscriber` with live PCM streaming for low post-recording latency.
- **Apple-native transcript cleanup:**
  - **Apple Private Cloud Compute** (default, iOS 27+) — streams cleaned text directly into the active text field with session prewarming and automatic offline fallback.
  - **Apple On-Device** — offline `SystemLanguageModel` cleanup.
  - **Cleanup Off** — raw on-device dictation (with Cohere Nano native filler stripping).
- **Writing controls:** Style presets (`Natural Clean`, `Concise Chat`, `Work`, `Polished Email`, `very casual`), custom instructions, style-linked custom dictionaries, voice snippets, `.cleardict` dictionary/snippet template sharing, mid-sentence cursor context awareness, and one-tap English/Spanish switching.

## Project Structure

- `ClearDictation/` — SwiftUI companion app (Settings, Dictionary & Snippets, History, Voice Scratchpad, Setup)
- `ClearDictationKeyboard/` — `UIInputViewController` custom keyboard extension (`RequestsOpenAccess = true`)
- `ClearDictationKit/` — Shared Swift package (pipeline, settings/history store, WAV writer, Core ML runtime, Apple Speech & Foundation Models integrations)
- `ClearDictationTests/` — iOS keyboard & `WKWebView` capture regression tests
- `project.yml` — XcodeGen specification for `ClearDictation.xcodeproj`

## Requirements & Building

- **Xcode 27.2+** and **iOS 27.0+**
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (if modifying `project.yml`)
- An Apple Developer account for device signing and App Groups

### Building for your own Apple Developer team

1. Update `DEVELOPMENT_TEAM`, `bundleIdPrefix`, and `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml`, plus the App Group ID (`group.wehbellc.ClearDictation`) in `ClearDictation/ClearDictation.entitlements`, `ClearDictationKeyboard/ClearDictationKeyboard.entitlements`, and `ClearDictationKit/Sources/ClearDictationKit/Constants.swift`.
2. Regenerate the Xcode project:
   ```sh
   xcodegen generate
   ```
3. **Private Cloud Compute entitlement note:** `com.apple.developer.private-cloud-compute` requires Apple approval on your Developer Team. If your team doesn't have it enabled yet, remove that key from both `.entitlements` files — the app falls back cleanly to **Apple On-Device** cleanup or raw on-device transcription.
4. Build and run tests:
   ```sh
   swift test --package-path ClearDictationKit
   xcodebuild -project ClearDictation.xcodeproj -scheme ClearDictation -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -quiet test
   ```

## On-Device Model Weights

When the user opts into **Cohere Transcribe 2.0 Nano**, the companion app downloads the pre-quantized Core ML bundle (`CohereTranscribe2Nano-v1-int8.zip`, SHA-256 verified) from this repository's [`cohere-nano-v1`](https://github.com/wehbs/ClearDictation/releases/tag/cohere-nano-v1) release, compiles it once in the companion app, and stores it in the shared App Group container for the keyboard extension.

## License & Third-Party Notices

ClearDictation is released under the [MIT License](LICENSE).

Portions of the on-device speech runtime in `ClearDictationKit/Sources/ClearDictationKit/OnDevice/` and the optional Cohere Transcribe 2.0 Nano model weights incorporate open-source work under MIT and Apache 2.0 licenses. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full details.
