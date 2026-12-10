// Adapted from Hex (https://github.com/anomalyco/hex)
// Copyright (c) 2026 Christopher Langton — MIT License.
// See THIRD_PARTY_NOTICES.md for full license terms.

import AVFAudio
import Foundation
#if canImport(Speech)
import Speech
#endif

public enum AppleOnDeviceTranscriberError: LocalizedError, Equatable, Sendable {
    case unavailableOnPlatform
    case unsupportedLanguage(String)
    case assetInstallFailed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .unavailableOnPlatform:
            #if os(macOS)
            "On-device Apple Speech requires macOS 26 or later."
            #else
            "On-device Apple Speech requires iOS 26 or later."
            #endif
        case .unsupportedLanguage(let language):
            "Apple Speech does not support '\(language)' on this device."
        case .assetInstallFailed(let detail):
            "Could not prepare Apple Speech asset: \(detail)"
        case .timedOut:
            "On-device speech transcription timed out. Please try again."
        }
    }
}

public enum AppleSpeechAssetState: Equatable, Sendable {
    case installed
    case notInstalled
    case downloading
    case unsupported
}

/// On-device iOS 26+ `SpeechAnalyzer` transcriber (`SpeechTranscriber` with `DictationTranscriber`
/// fallback), supporting custom vocabulary hints via `AnalysisContext.contextualStrings`.
public enum AppleOnDeviceTranscriber {
    public static func assetStatus(languageCode: String) async -> AppleSpeechAssetState {
        #if canImport(Speech)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            return await assetStatusIOS26(languageCode: languageCode)
        }
        #else
        if #available(macOS 26.0, *) {
            return await assetStatusIOS26(languageCode: languageCode)
        }
        #endif
        #endif
        return .unsupported
    }

    public static func transcribe(
        wavURL: URL,
        languageCode: String,
        vocabularyTerms: [String] = []
    ) async throws -> String {
        #if canImport(Speech)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            return try await transcribeIOS26(
                wavURL: wavURL,
                languageCode: languageCode,
                vocabularyTerms: vocabularyTerms
            )
        }
        #else
        if #available(macOS 26.0, *) {
            return try await transcribeIOS26(
                wavURL: wavURL,
                languageCode: languageCode,
                vocabularyTerms: vocabularyTerms
            )
        }
        #endif
        #endif
        throw AppleOnDeviceTranscriberError.unavailableOnPlatform
    }

    public static func prepareAssets(languageCode: String) async throws {
        #if canImport(Speech)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            let module = try await resolveModule(languageCode: languageCode)
            try await ensureAssetsInstalled(for: module)
            return
        }
        #else
        if #available(macOS 26.0, *) {
            let module = try await resolveModule(languageCode: languageCode)
            try await ensureAssetsInstalled(for: module)
            return
        }
        #endif
        #endif
        throw AppleOnDeviceTranscriberError.unavailableOnPlatform
    }

    /// Releases any retained Apple Speech models (useful on memory warnings inside keyboard extensions).
    public static func releaseRetainedModels() async {
        #if canImport(Speech)
        if #available(iOS 26.0, macOS 26.0, *) {
            await SpeechModels.endRetention()
        }
        #endif
    }

    #if canImport(Speech)
    @available(iOS 26.0, macOS 26.0, *)
    private enum ResolvedModule {
        case speech(SpeechTranscriber, Locale)
        case dictation(DictationTranscriber, Locale)

        var speechModule: any SpeechModule {
            switch self {
            case .speech(let transcriber, _): transcriber
            case .dictation(let transcriber, _): transcriber
            }
        }

        var locale: Locale {
            switch self {
            case .speech(_, let locale), .dictation(_, let locale): locale
            }
        }

        func collectFinalText() async throws -> String {
            var segments: [String] = []
            switch self {
            case .speech(let transcriber, _):
                for try await result in transcriber.results where result.isFinal {
                    segments.append(String(result.text.characters))
                }
            case .dictation(let transcriber, _):
                for try await result in transcriber.results where result.isFinal {
                    segments.append(String(result.text.characters))
                }
            }
            return segments.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func resolveModule(languageCode: String) async throws -> ResolvedModule {
        let trimmed = languageCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateIdentifiers: [String] = {
            if trimmed.isEmpty || trimmed.lowercased() == "auto" {
                return Locale.preferredLanguages + [Locale.current.identifier, "en-US"]
            }

            let baseLang = Locale(identifier: trimmed).language.languageCode?.identifier.lowercased()
                ?? trimmed.lowercased()
            let matchingPreferred = Locale.preferredLanguages.filter { id in
                Locale(identifier: id).language.languageCode?.identifier.lowercased() == baseLang
            }

            var candidates: [String] = []
            // Prefer user's matching regional locale (e.g. en-GB / es-MX) before generic defaults,
            // and never silently fall back to a different language when an explicit code was requested.
            if trimmed.contains("-") || trimmed.contains("_") {
                candidates.append(trimmed)
            }
            candidates.append(contentsOf: matchingPreferred)
            switch baseLang {
            case "en":
                candidates.append(contentsOf: ["en-US", "en"])
            case "es":
                candidates.append(contentsOf: ["es-US", "es-ES", "es-MX", "es"])
            default:
                candidates.append(trimmed)
            }

            var seen = Set<String>()
            return candidates.filter { seen.insert($0).inserted }
        }()

        for id in candidateIdentifiers {
            let locale = Locale(identifier: id)
            if SpeechTranscriber.isAvailable,
               let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
                return .speech(SpeechTranscriber(locale: supported, preset: .transcription), supported)
            }
            if let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
                return .dictation(DictationTranscriber(locale: supported, preset: .longDictation), supported)
            }
        }
        throw AppleOnDeviceTranscriberError.unsupportedLanguage(trimmed.isEmpty ? Locale.current.identifier : trimmed)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func assetStatusIOS26(languageCode: String) async -> AppleSpeechAssetState {
        guard let resolved = try? await resolveModule(languageCode: languageCode) else {
            return .unsupported
        }
        let status = await AssetInventory.status(forModules: [resolved.speechModule])
        switch status {
        case .installed:
            return .installed
        case .downloading:
            return .downloading
        case .supported:
            return .notInstalled
        case .unsupported:
            return .unsupported
        @unknown default:
            return .notInstalled
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func ensureAssetsInstalled(for resolved: ResolvedModule) async throws {
        let status = await AssetInventory.status(forModules: [resolved.speechModule])
        switch status {
        case .installed:
            await reserveLocaleBestEffort(resolved.locale)
            return
        case .unsupported:
            throw AppleOnDeviceTranscriberError.unsupportedLanguage(resolved.locale.identifier)
        case .supported, .downloading:
            break
        @unknown default:
            break
        }

        await reserveLocaleBestEffort(resolved.locale)
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [resolved.speechModule]) {
                try await request.downloadAndInstall()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AppleOnDeviceTranscriberError.assetInstallFailed(error.localizedDescription)
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func reserveLocaleBestEffort(_ locale: Locale) async {
        let key = locale.identifier(.bcp47)
        var reserved = await AssetInventory.reservedLocales
        guard !reserved.contains(where: { $0.identifier(.bcp47) == key }) else { return }
        let limit = AssetInventory.maximumReservedLocales
        while reserved.count >= max(1, limit), let oldest = reserved.first {
            reserved.removeFirst()
            _ = await AssetInventory.release(reservedLocale: oldest)
        }
        _ = try? await AssetInventory.reserve(locale: locale)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func transcribeIOS26(
        wavURL: URL,
        languageCode: String,
        vocabularyTerms: [String]
    ) async throws -> String {
        let resolved = try await resolveModule(languageCode: languageCode)
        try await ensureAssetsInstalled(for: resolved)

        let analyzer = SpeechAnalyzer(
            modules: [resolved.speechModule],
            options: SpeechAnalyzer.Options(
                priority: .userInitiated,
                modelRetention: .whileInUse
            )
        )

        let cleanTerms = Array(
            vocabularyTerms
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 2 && $0.count <= 64 }
                .prefix(100)
        )
        if !cleanTerms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = cleanTerms
            try? await analyzer.setContext(context)
        }

        let audioFile = try AVAudioFile(forReading: wavURL)
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    async let transcript = resolved.collectFinalText()
                    try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
                    return try await transcript
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(20))
                    await analyzer.cancelAndFinishNow()
                    throw AppleOnDeviceTranscriberError.timedOut
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else {
                    await analyzer.cancelAndFinishNow()
                    throw AppleOnDeviceTranscriberError.timedOut
                }
                return first
            }
        } onCancel: {
            Task {
                await analyzer.cancelAndFinishNow()
            }
        }
    }
    #endif
}
