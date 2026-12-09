// Adapted from Hex (https://github.com/anomalyco/hex)
// Copyright (c) 2026 Christopher Langton — MIT License.
// Model weights: Cohere Transcribe 2.0 Nano — Apache 2.0 License.
// See THIRD_PARTY_NOTICES.md for full license terms.

import CryptoKit
import Foundation
#if !os(macOS)
import os
#endif

/// Shared App Group storage & hardware gates for the pre-quantized 35 s `int8_pc`
/// Cohere Transcribe 2.0 Nano Core ML bundle (100% Neural Engine, Apache 2.0, 14 languages).
///
/// The companion app downloads and compiles `.mlpackage` -> `.mlmodelc` into the shared App Group;
/// the keyboard extension only loads pre-compiled bundles (zero network, zero compilation).
public enum CohereNanoModelStore {
    public struct Release: Equatable, Sendable {
        public let tag: String
        public let asset: String
        public let bytes: Int64
        public let sha256: String

        public init(tag: String, asset: String, bytes: Int64, sha256: String) {
            self.tag = tag
            self.asset = asset
            self.bytes = bytes
            self.sha256 = sha256
        }

        public var downloadURL: URL {
            URL(string: "https://github.com/anomalyco/hex/releases/download/\(tag)/\(asset)")!
        }

        public var compiledEncoderName: String { "CohereNanoEncoder.\(sha256.prefix(16)).mlmodelc" }
        public var compiledDecoderName: String { "CohereNanoDecoder.\(sha256.prefix(16)).mlmodelc" }
    }

    public static let release = Release(
        tag: "ios-cohere-nano-v1",
        asset: "CohereTranscribe2Nano-v1-int8.zip",
        bytes: 417_967_250,
        sha256: "4bfe3d3d008bb4637cd9124ebf4f4c1548b7bc7c7a83ed23cf5c557ac170ca76"
    )

    public static let folderName = "cohere-nano-v1"
    public static let encoderPackageName = "CohereNanoEncoder.mlpackage"
    public static let decoderPackageName = "CohereNanoDecoder.mlpackage"
    public static let embedTokensName = "embed_tokens_16384x1024_i8.bin"
    public static let embedScalesName = "embed_scales_16384_f16.bin"
    public static let ropeCosName = "dec_rope_cos_256x128_f16.bin"
    public static let ropeSinName = "dec_rope_sin_256x128_f16.bin"
    public static let melFiltersName = "mel_filters_128x257_f32.bin"
    public static let tokenizerName = "tokenizer.json"
    public static let metadataName = "metadata.json"
    public static let licensesName = "LICENSES.md"
    public static let completeMarker = ".complete"

    /// Auto-LID token ID (`<|unklang|>`), covering all 14 languages automatically.
    public static let autoLanguageTokenID: Int32 = 21

    /// Supported ISO 639-1 base language codes (14) mapped to their decoder prompt token IDs.
    public static let languageTokenIDs: [String: Int32] = [
        "ar": 28,
        "de": 76,
        "el": 77,
        "en": 62,
        "es": 169,
        "fr": 69,
        "it": 97,
        "ja": 98,
        "ko": 110,
        "nl": 60,
        "pl": 148,
        "pt": 149,
        "vi": 194,
        "zh": 50,
    ]

    public static func tokenID(for languageCode: String?) -> Int32 {
        guard let languageCode else { return autoLanguageTokenID }
        let trimmed = languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "auto" else { return autoLanguageTokenID }
        let base = Locale(identifier: trimmed).language.languageCode?.identifier.lowercased()
            ?? String(trimmed.prefix(2))
        return languageTokenIDs[base] ?? autoLanguageTokenID
    }

    public static let sidecarFiles = [
        embedTokensName,
        embedScalesName,
        ropeCosName,
        ropeSinName,
        melFiltersName,
    ]

    public static let requiredFiles = sidecarFiles + [
        tokenizerName,
        metadataName,
        licensesName,
    ]

    public static let archiveEntries = [
        encoderPackageName,
        decoderPackageName,
    ] + requiredFiles

    public static var modelsRoot: URL {
        if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ClearDictationConstants.appGroupID
        ) {
            return container.appendingPathComponent("SpeechModels", isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("ClearDictation", isDirectory: true)
            .appendingPathComponent("SpeechModels", isDirectory: true)
    }

    public static var directory: URL {
        modelsRoot.appendingPathComponent(folderName, isDirectory: true)
    }

    public static func prepareRoot(_ root: URL = modelsRoot) throws {
        var folder = root
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    public struct Installed: Equatable, Sendable {
        public let directory: URL
        public let encoder: URL
        public let decoder: URL
        public let embedTokens: URL
        public let embedScales: URL
        public let ropeCos: URL
        public let ropeSin: URL
        public let melFilters: URL
        public let tokenizer: URL
        public let metadata: URL
        public let licenses: URL
    }

    public static func installed(
        in directory: URL = directory,
        release: Release = release,
        requiresMarker: Bool = true
    ) -> Installed? {
        let fm = FileManager.default
        if requiresMarker {
            guard let marker = try? String(
                contentsOf: directory.appendingPathComponent(completeMarker),
                encoding: .utf8
            ), marker.trimmingCharacters(in: .whitespacesAndNewlines) == release.sha256 else {
                return nil
            }
        }
        let encoder = resolveCompiled(
            pinned: release.compiledEncoderName,
            fallback: "CohereNanoEncoder.mlmodelc",
            in: directory,
            allowFallback: !requiresMarker,
            fm: fm
        )
        let decoder = resolveCompiled(
            pinned: release.compiledDecoderName,
            fallback: "CohereNanoDecoder.mlmodelc",
            in: directory,
            allowFallback: !requiresMarker,
            fm: fm
        )
        guard let encoder, let decoder else { return nil }
        for name in requiredFiles {
            guard isRegularFile(directory.appendingPathComponent(name), fm) else { return nil }
        }
        return Installed(
            directory: directory,
            encoder: encoder,
            decoder: decoder,
            embedTokens: directory.appendingPathComponent(embedTokensName),
            embedScales: directory.appendingPathComponent(embedScalesName),
            ropeCos: directory.appendingPathComponent(ropeCosName),
            ropeSin: directory.appendingPathComponent(ropeSinName),
            melFilters: directory.appendingPathComponent(melFiltersName),
            tokenizer: directory.appendingPathComponent(tokenizerName),
            metadata: directory.appendingPathComponent(metadataName),
            licenses: directory.appendingPathComponent(licensesName)
        )
    }

    public static func isInstalled(
        in directory: URL = directory,
        release: Release = release,
        requiresMarker: Bool = true
    ) -> Bool {
        installed(in: directory, release: release, requiresMarker: requiresMarker) != nil
    }

    // MARK: - Hardware & Memory Gates

    /// 8 GB+ iPhones only inside the keyboard extension to avoid 6 GB jetsam limits.
    public static let minimumKeyboardPhysicalMemory: UInt64 = 7_000_000_000

    /// Minimum free memory inside the keyboard extension before loading Core ML ANE models.
    public static let minimumKeyboardAvailableMemory: UInt64 = 24 << 20

    public static func currentAvailableMemory() -> UInt64 {
        #if os(macOS)
        return 0
        #else
        return UInt64(max(0, os_proc_available_memory()))
        #endif
    }

    public static func isKeyboardEligible(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        physicalMemory >= minimumKeyboardPhysicalMemory
    }

    public static func hasKeyboardMemoryHeadroom(
        available: UInt64? = nil
    ) -> Bool {
        if let available {
            return available >= minimumKeyboardAvailableMemory
        }
        #if os(macOS) || targetEnvironment(simulator)
        return true
        #else
        return currentAvailableMemory() >= minimumKeyboardAvailableMemory
        #endif
    }

    // MARK: - File & Checksum Utilities

    public static func fileSize(of url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    public static func bytesOnDisk(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        var isDir: ObjCBool = false
        fm.fileExists(atPath: url.path, isDirectory: &isDir)
        if !isDir.boolValue {
            return fileSize(of: url) ?? 0
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    public static func freeDiskSpaceBytes(at url: URL = modelsRoot) -> Int64? {
        let checkURL = FileManager.default.fileExists(atPath: url.path)
            ? url
            : url.deletingLastPathComponent()
        let values = try? checkURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let regular = values?.volumeAvailableCapacity {
            return Int64(regular)
        }
        return nil
    }

    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1 << 20
        while true {
            let done: Bool = try autoreleasepool {
                let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { return true }
                hasher.update(data: chunk)
                return false
            }
            if done { break }
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func resolveCompiled(
        pinned: String,
        fallback: String,
        in directory: URL,
        allowFallback: Bool,
        fm: FileManager
    ) -> URL? {
        let pinnedURL = directory.appendingPathComponent(pinned, isDirectory: true)
        if isDirectory(pinnedURL, fm) { return pinnedURL }
        guard allowFallback else { return nil }
        let fallbackURL = directory.appendingPathComponent(fallback, isDirectory: true)
        return isDirectory(fallbackURL, fm) ? fallbackURL : nil
    }

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isRegularFile(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}

/// Crash/Jetsam guard stored in App Group UserDefaults.
/// If iOS terminates the keyboard extension mid-load, `lastLoadWasInterrupted` stays true on the
/// next launch so the keyboard automatically falls back to Apple Speech instead of boot-looping.
public struct CohereNanoLoadGuard: Sendable {
    private final class DefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults
        init(_ defaults: UserDefaults) {
            self.defaults = defaults
        }
    }

    private let store: DefaultsBox
    private let keyPrefix: String

    public init(
        suiteName: String? = ClearDictationConstants.appGroupID,
        keyPrefix: String = "cleardictation.cohereNano.loadGuard"
    ) {
        let resolved: UserDefaults
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            resolved = suite
        } else {
            resolved = .standard
        }
        self.store = DefaultsBox(resolved)
        self.keyPrefix = keyPrefix
    }

    /// Auto-clears a previous Jetsam interruption after 24 hours so one transient memory spike
    /// doesn't permanently disable Cohere Nano until reinstall.
    public static let interruptionCooldown: TimeInterval = 24 * 60 * 60

    private var defaults: UserDefaults { store.defaults }

    private var loadingKey: String { "\(keyPrefix).loading" }
    private var interruptedKey: String { "\(keyPrefix).interrupted" }
    private var interruptedAtKey: String { "\(keyPrefix).interruptedAt" }

    public var lastLoadWasInterrupted: Bool {
        let store = defaults
        guard store.bool(forKey: interruptedKey) else { return false }
        let timestamp = store.double(forKey: interruptedAtKey)
        if timestamp > 0, Date().timeIntervalSince1970 - timestamp >= Self.interruptionCooldown {
            store.set(false, forKey: interruptedKey)
            store.removeObject(forKey: interruptedAtKey)
            return false
        }
        return true
    }

    /// Call once on keyboard extension launch to convert any lingering `loading` flag into `interrupted`.
    public func noteLaunch() {
        let store = defaults
        if store.bool(forKey: loadingKey) {
            store.set(true, forKey: interruptedKey)
            store.set(Date().timeIntervalSince1970, forKey: interruptedAtKey)
            store.set(false, forKey: loadingKey)
        }
    }

    public func beginLoad() {
        defaults.set(true, forKey: loadingKey)
    }

    public func finishLoad(succeeded: Bool) {
        let store = defaults
        store.set(false, forKey: loadingKey)
        if succeeded {
            store.set(false, forKey: interruptedKey)
            store.removeObject(forKey: interruptedAtKey)
        }
    }

    public func reset() {
        let store = defaults
        store.removeObject(forKey: loadingKey)
        store.removeObject(forKey: interruptedKey)
        store.removeObject(forKey: interruptedAtKey)
    }
}
