# ClearDictation

A voice-first iOS 27+ custom keyboard and SwiftUI companion app that transcribes speech on-device and cleans it up locally with **Clear Local** (`LFM3-1.7B` on the Apple Neural Engine) or Apple Intelligence — no accounts, subscriptions, ads, or tracking required, plus optional ChatGPT sign-in and Bring-Your-Own-Key OpenAI and Gemini modes.

## Features

- **In-keyboard microphone capture:** Records directly inside the keyboard extension without app-switching via an invisible `WKWebView` audio worklet streaming 16 kHz mono PCM into Swift.
- **On-device speech-to-text (default):**
  - **Cohere Transcribe 2.0 Nano** — optional 357 MB quantized Core ML bundle running on the Apple Neural Engine (8 GB+ iPhones, downloaded on demand into the shared App Group container).
  - **Apple Speech** — built-in `SpeechAnalyzer` + `SpeechTranscriber` (0 MB download, default on `< 8 GB` iPhones) with live PCM streaming for low post-recording latency.
- **Transcript cleanup and cloud options:**
  - **Clear Local** (100% offline English cleanup, Apple Neural Engine) — custom fine-tuned derivative of **Liquid AI `LFM3-1.7B`** (48k pruned vocabulary, 1,024-token context, mixed LUT6/INT8 Multi-Function Core ML `prefill64` + `decode`, deduplicated tied embeddings) running 100% on the iPhone Neural Engine directly inside the keyboard extension (~91 MB peak dirty RAM under iOS's 177 MB Jetsam limit) with offline G2P phonetic span retrieval for contextual dictionary entries.
  - **Apple Private Cloud Compute** (iOS 27+) — streams cleaned text directly into the active text field with session prewarming and automatic offline/guardrail fallback.
  - **Apple On-Device** — 100% offline `SystemLanguageModel` cleanup.
  - **ChatGPT** uses GPT-6.2 Sol at Standard speed and low reasoning after local speech recognition. Choose **Settings → Cleanup → Provider → ChatGPT**, tap **Continue with ChatGPT**, and enable **AI Cleanup**. The app and keyboard share a renewable session in the device Keychain. Requests use your plan allowance or credits and never switch to API billing. Select ChatGPT again to manage usage or sign out.
  - **OpenAI Fast** (optional BYOK, `gpt-6.2-sol`) — streaming text cleanup after on-device STT (audio stays on your iPhone, `store: false`, API key stored locally in your iPhone's Keychain).
  - **OpenAI Audio** (optional BYOK, `gpt-6.3-astra`) — single-pass 32 kbps AAC audio transcription and cleanup (`store: false`).
  - **Gemini Audio** (optional BYOK, `gemini-helium`) — single-pass 32 kbps AAC audio transcription and cleanup (`thinkingLevel: "low"`, API key stored locally in your iPhone's Keychain).
  - **Cleanup Off** — raw on-device dictation (with Cohere Nano native filler stripping).
- **Writing controls:** Style presets (`Natural`, `Concise`, `Polished`, `very casual`), custom instructions, style-linked custom dictionaries, voice snippets, `.cleardict` dictionary/snippet template sharing, bounded mid-sentence cursor context awareness (password, one-time-code, and payment fields excluded), and one-tap **Auto / EN / ES** language switching with mid-sentence code-switching preservation.

## Project Structure

- `ClearDictation/` — SwiftUI companion app (Home, Scratchpad, Dictionary, Snippets, History, Settings, Setup)
- `ClearDictationKeyboard/` — `UIInputViewController` custom keyboard extension (`RequestsOpenAccess = true`)
- `ClearDictationKit/` — Shared Swift package (pipeline, settings/history store, Keychain, WAV/M4A encoders, Core ML runtime, Apple Speech, Foundation Models & optional OpenAI/Gemini clients)
- `ClearDictationTests/` — iOS keyboard & `WKWebView` capture regression tests
- `docs/` — Static landing, Privacy Policy, and Support pages hosted via GitHub Pages
- `project.yml` — XcodeGen specification for `ClearDictation.xcodeproj`

## Requirements & Building

- **Xcode 27.2+** and **iOS 27.0+**
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (if modifying `project.yml`)
- An Apple Developer account for device signing, App Groups, and Keychain sharing

### Building for your own Apple Developer team

1. Update `DEVELOPMENT_TEAM`, `bundleIdPrefix`, and `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml`, plus the App Group ID (`group.wehbellc.ClearDictation`) and Keychain access group (`$(AppIdentifierPrefix)wehbellc.ClearDictation`) in `ClearDictation/ClearDictation.entitlements`, `ClearDictationKeyboard/ClearDictationKeyboard.entitlements`, and `ClearDictationKit/Sources/ClearDictationKit/Constants.swift`.
2. Regenerate the Xcode project:
   ```sh
   xcodegen generate
   ```
3. **Private Cloud Compute entitlement note:** `com.apple.developer.private-cloud-compute` requires Apple approval on your Developer Team. If your team doesn't have it enabled yet, remove that key from both `.entitlements` files — the app falls back cleanly to **Apple On-Device** cleanup, raw on-device transcription, or optional BYOK OpenAI/Gemini modes.
4. Build and run tests:
   ```sh
   swift test --package-path ClearDictationKit
   xcodebuild -project ClearDictation.xcodeproj -scheme ClearDictation -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -quiet test
   ```

## On-Device Model Weights

- **Cohere Transcribe 2.0 Nano** — when enabled, the companion app downloads the mixed LUT6/INT8 Core ML bundle (`CohereTranscribe2Nano-v2-lut6-3584-dedup.zip`, 357 MB, SHA-256 verified) from this repository's [`cohere-nano-v2`](https://github.com/wehbs/ClearDictation/releases/tag/cohere-nano-v2) release, extracts its deduplicated embeddings and compiles it once in the companion app, and stores it in the shared App Group container for the keyboard extension.
- **Clear Local v4.2 (`LFM3-1.7B`)** — when enabled, the companion app downloads the 48k-vocab LUT6/INT8 Core ML bundle (`ClearDictationLocal-v4.2-lut6-1024-dedup.zip`, ~1.23 GB, SHA-256 verified) from this repository's [`clear-local-v4`](https://github.com/wehbs/ClearDictation/releases/tag/clear-local-v4) release, compiles it once into the shared App Group container alongside a memory-mapped tokenizer cache, and loads it directly on the Neural Engine inside the keyboard extension.

## License & Third-Party Notices

ClearDictation is released under the [MIT License](LICENSE).

Portions of the on-device runtime in `ClearDictationKit/Sources/ClearDictationKit/OnDevice/` and the optional Cohere Transcribe 2.0 Nano and Clear Local (`LiquidAI/LFM3-1.7B`) model weights incorporate open-source work under the MIT License, Apache 2.0, and LFM Open License v1.0. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full details.
