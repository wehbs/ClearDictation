// Adapted from Hex (https://github.com/anomalyco/hex)
// Copyright (c) 2026 Christopher Langton — MIT License.
// Model weights: Cohere Transcribe 2.0 Nano — Apache 2.0 License.
// See THIRD_PARTY_NOTICES.md for full license terms.

import CryptoKit
import Darwin
import Foundation
import MachO
#if !os(macOS)
import os
#endif

/// Shared App Group storage & hardware gates for the pre-quantized 35.84 s mixed LUT6/INT8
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
            URL(string: "https://github.com/wehbs/ClearDictation/releases/download/\(tag)/\(asset)")!
        }

        public var compiledEncoderName: String { "ClearSpeechEncoder.\(sha256.prefix(16)).mlmodelc" }
        public var compiledDecoderName: String { "ClearSpeechDecoder.\(sha256.prefix(16)).mlmodelc" }
    }

    public static let release = Release(
        tag: "cohere-nano-v2",
        asset: "CohereTranscribe2Nano-v2-lut6-3584-dedup.zip",
        bytes: 357_301_696,
        sha256: "a1bcbcf62c82d096a05b6fb1b9504a5b4bea778ea676de0cc658df4eb07860e0"
    )

    public static let folderName = "cohere-nano-v2"
    public static let legacyFolderNames = ["cohere-nano-v1"]
    public static let encoderPackageName = "ClearSpeechEncoder.mlpackage"
    public static let decoderPackageName = "ClearSpeechDecoder.mlpackage"
    public static let embedDedupManifestName = "embed_dedup_manifest.json"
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
        embedDedupManifestName,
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
            fallback: "ClearSpeechEncoder.mlmodelc",
            in: directory,
            allowFallback: !requiresMarker,
            fm: fm
        )
        let decoder = resolveCompiled(
            pinned: release.compiledDecoderName,
            fallback: "ClearSpeechDecoder.mlmodelc",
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

    /// True when an older Cohere Nano bundle (such as `cohere-nano-v1`) or stale unpack
    /// staging folder is still on disk under `root`.
    public static func hasLegacyInstall(in root: URL = modelsRoot) -> Bool {
        let fm = FileManager.default
        return legacyFolderNames.contains { legacy in
            fm.fileExists(atPath: root.appendingPathComponent(legacy, isDirectory: true).path)
                || fm.fileExists(atPath: root.appendingPathComponent(".\(legacy).unpacking", isDirectory: true).path)
        }
    }

    // MARK: - Hardware & Memory Gates

    /// Live process memory snapshot measured via `task_info(TASK_VM_INFO)` + `os_proc_available_memory()`.
    /// Separates Neural Engine allocations (which live outside the keyboard extension's Jetsam footprint ledger)
    /// from process RAM.
    public struct KeyboardMemorySnapshot: Equatable, Sendable {
        public let footprint: UInt64
        public let available: UInt64
        public let neural: UInt64
        /// True when `task_info(TASK_VM_INFO)` succeeded and `footprint` / `neural` are valid live readings.
        public let hasTaskVMInfo: Bool

        public var limit: UInt64 {
            footprint &+ available
        }

        public init(
            footprint: UInt64,
            available: UInt64,
            neural: UInt64,
            hasTaskVMInfo: Bool = true
        ) {
            self.footprint = footprint
            self.available = available
            self.neural = neural
            self.hasTaskVMInfo = hasTaskVMInfo
        }

        public static func current() -> KeyboardMemorySnapshot {
            #if os(macOS) || targetEnvironment(simulator)
            return KeyboardMemorySnapshot(footprint: 0, available: 0, neural: 0, hasTaskVMInfo: false)
            #else
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
            )
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            let avail = UInt64(max(0, os_proc_available_memory()))
            guard result == KERN_SUCCESS else {
                return KeyboardMemorySnapshot(footprint: 0, available: avail, neural: 0, hasTaskVMInfo: false)
            }
            let neuralBytes = UInt64(max(0, info.ledger_tag_neural_nofootprint))
                &+ UInt64(max(0, info.ledger_tag_neural_nofootprint_compressed))
            return KeyboardMemorySnapshot(
                footprint: info.phys_footprint,
                available: avail,
                neural: neuralBytes,
                hasTaskVMInfo: true
            )
            #endif
        }
    }

    /// 8 GB+ iPhones only inside the keyboard extension to avoid 6 GB jetsam limits.
    public static let minimumKeyboardPhysicalMemory: UInt64 = 7_000_000_000

    /// Minimum free memory inside the keyboard extension before pre-warming `WKWebView`.
    public static let minimumKeyboardAvailableMemory: UInt64 = 24 << 20

    /// Keyboard process memory budget:
    /// - Recording footprint (~91 MB) + transcription spike (~16 MB) + margin (24 MB) = 131 MB limit.
    /// - Cold/warm model load spike (~42 MB) + margin (16 MB) = 58 MB available headroom.
    /// - Transcription spike (~16 MB) + margin (8 MB) + ~128 KB/s audio working headroom.
    public static let minimumKeyboardProcessLimit: UInt64 = 131 << 20
    public static let minimumKeyboardLoadHeadroom: UInt64 = 58 << 20
    /// Free headroom (`72 MB`) above which the keyboard overlaps Cohere Nano warm-up immediately
    /// alongside `WKWebView` boot instead of waiting for page load.
    public static let minimumKeyboardParallelWarmupHeadroom: UInt64 = 72 << 20
    public static let minimumKeyboardTranscribeHeadroom: UInt64 = 24 << 20
    public static let keyboardAudioCostPerSecondBytes: UInt64 = (1 << 20) / 8
    /// Single encoder/decoder window ceiling for Cohere Nano (`CohereNanoRuntime` chunks longer audio into `<= 30 s` windows).
    public static let maxKeyboardAudioDuration: TimeInterval = 35.0
    /// Minimum Neural Engine ledger delta confirming Core ML loaded onto ANE rather than CPU.
    public static let minimumNeuralEngineLedgerDelta: UInt64 = 20 << 20
    /// Conservative isolated Neural Engine floor confirming Cohere Nano (~426 MiB real ANE footprint)
    /// is resident on ANE when no peer model is loaded (covers post-eviction drain & E5RT surface reuse).
    public static let minimumIsolatedNeuralBytes: UInt64 = 200 << 20

    public static func currentAvailableMemory() -> UInt64 {
        #if os(macOS)
        return 0
        #else
        return UInt64(max(0, os_proc_available_memory()))
        #endif
    }

    public static func isKeyboardEligible() -> Bool {
        DeviceHardwareProfile.isCurrentDeviceOnDeviceModelEligible
    }

    public static func isKeyboardEligible(
        physicalMemory: UInt64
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

    private static let aneVerifiedSHAKey = "cleardictation.cohereNano.aneVerifiedSHA"
    private static let anePlanVerifiedSHAKey = "cleardictation.cohereNano.anePlanVerifiedSHA"
    private static let legacyCompanionANEWarmedSHAKey = "cleardictation.cohereNano.aneWarmedSHA"
    private static let aneRuntimeVerifiedSHAKey = "cleardictation.cohereNano.aneRuntimeVerifiedSHA"
    private static let anePlanUnsupportedSHAKey = "cleardictation.cohereNano.anePlanUnsupportedSHA"
    private static let keyboardWarmedTokenKey = "cleardictation.cohereNano.keyboardWarmedToken"
    private static let keyboardWarmupActiveAtKey = "cleardictation.cohereNano.keyboardWarmupActiveAt"
    private static let keyboardWarmupMarkerFilename = "cleardictation.cohereNano.e5rt-warmed.txt"
    private static let keyboardWarmupActiveTTL: TimeInterval = 90
    private static let companionWarmupActiveAtKey = "cleardictation.cohereNano.companionWarmupActiveAt"
    private static let companionWarmupActiveTTL: TimeInterval = 90

    /// Combines the model SHA-256 with the host OS build string so iOS updates that invalidate
    /// `aned`'s plan cache trigger a fresh companion-app warm-up.
    public static func aneVerificationToken(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString
    ) -> String {
        "\(sha256)|\(osVersion)"
    }

    public static func aneUnsupportedToken(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        policyVersion: String = NeuralEngineComputePlanInspector.policyVersion
    ) -> String {
        "\(sha256)|\(osVersion)|\(policyVersion)"
    }

    public static let currentKeyboardBinaryUUID: String? = keyboardBinaryUUID(bundle: .main)

    /// Returns the Mach-O `LC_UUID` of the `ClearDictationKeyboard` executable. Both the companion
    /// app (`PlugIns/ClearDictationKeyboard.appex/ClearDictationKeyboard`) and the keyboard extension
    /// itself (`Bundle.main.executableURL`) resolve to the exact same UUID, which changes on every
    /// rebuild/sideload/TestFlight/App Store update even when `CFBundleVersion` is unchanged.
    public static func keyboardBinaryUUID(bundle: Bundle = .main) -> String? {
        if bundle.bundleURL.pathExtension == "appex", let execURL = bundle.executableURL {
            return readMachOUUID(at: execURL)
        }
        if let pluginsURL = bundle.builtInPlugInsURL {
            let keyboardExec = pluginsURL
                .appendingPathComponent("ClearDictationKeyboard.appex", isDirectory: true)
                .appendingPathComponent("ClearDictationKeyboard", isDirectory: false)
            if FileManager.default.fileExists(atPath: keyboardExec.path) {
                return readMachOUUID(at: keyboardExec)
            }
        }
        return nil
    }

    /// Reads the 16-byte `LC_UUID` load command from a Mach-O executable (thin 64-bit or fat/universal).
    public static func readMachOUUID(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let headerData = try? handle.read(upToCount: 65_536), headerData.count >= 32 else {
            return nil
        }

        func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
            var value: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &value) { dst in
                data.copyBytes(to: dst, from: offset..<(offset + 4))
            }
            return value
        }

        func parseThin64(_ data: Data) -> String? {
            guard data.count >= MemoryLayout<mach_header_64>.size else { return nil }
            let magic = readUInt32(data, at: 0)
            guard magic == MH_MAGIC_64 else { return nil }
            let ncmds = readUInt32(data, at: 16)
            var offset = MemoryLayout<mach_header_64>.size
            for _ in 0..<ncmds {
                guard offset + 8 <= data.count else { break }
                let cmd = readUInt32(data, at: offset)
                let cmdsize = Int(readUInt32(data, at: offset + 4))
                guard cmdsize >= 8, offset + cmdsize <= data.count else { break }
                if cmd == UInt32(LC_UUID), cmdsize >= 24 {
                    let b = data[(offset + 8)..<(offset + 24)]
                    let bytes = Array(b)
                    let uuid = UUID(uuid: (
                        bytes[0], bytes[1], bytes[2], bytes[3],
                        bytes[4], bytes[5], bytes[6], bytes[7],
                        bytes[8], bytes[9], bytes[10], bytes[11],
                        bytes[12], bytes[13], bytes[14], bytes[15]
                    ))
                    return uuid.uuidString
                }
                offset += cmdsize
            }
            return nil
        }

        let magic = readUInt32(headerData, at: 0)
        if magic == MH_MAGIC_64 {
            return parseThin64(headerData)
        }
        if magic == FAT_CIGAM || magic == FAT_MAGIC {
            let swap = (magic == FAT_CIGAM)
            let rawCount = readUInt32(headerData, at: 4)
            let archCount = Int(swap ? rawCount.byteSwapped : rawCount)
            var chosenOffset: UInt64?
            for idx in 0..<min(archCount, 16) {
                let entryStart = 8 + idx * 20
                guard entryStart + 20 <= headerData.count else { break }
                let rawCPU = readUInt32(headerData, at: entryStart)
                let cpu = Int32(bitPattern: swap ? rawCPU.byteSwapped : rawCPU)
                let rawOff = readUInt32(headerData, at: entryStart + 8)
                let sliceOffset = UInt64(swap ? rawOff.byteSwapped : rawOff)
                if chosenOffset == nil || cpu == CPU_TYPE_ARM64 {
                    chosenOffset = sliceOffset
                    if cpu == CPU_TYPE_ARM64 { break }
                }
            }
            if let sliceOffset = chosenOffset {
                try? handle.seek(toOffset: sliceOffset)
                if let sliceData = try? handle.read(upToCount: 65_536) {
                    return parseThin64(sliceData)
                }
            }
        }
        return nil
    }

    /// Combines model SHA-256, host OS version, app build number, and keyboard binary UUID so
    /// fresh installs, sideloads, app updates, iOS updates, and model changes trigger upfront
    /// keyboard E5RT warm-up gating.
    public static func keyboardWarmupToken(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        binaryUUID: String? = nil
    ) -> String {
        let resolvedUUID = binaryUUID ?? currentKeyboardBinaryUUID
        if let resolvedUUID, !resolvedUUID.isEmpty {
            return "\(sha256)|\(osVersion)|\(build)|\(resolvedUUID)"
        }
        return "\(sha256)|\(osVersion)|\(build)"
    }

    public static var defaultKeyboardWarmupMarkerURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(keyboardWarmupMarkerFilename, isDirectory: false)
    }

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard
    }

    /// True when an actual `MLComputePlan` inspection verified Cohere Nano for this artifact & OS.
    /// Reads through the untainted legacy companion `aneWarmedSHA` key for seamless upgrade migration.
    public static func isANEPlanVerified(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = aneVerificationToken(for: sha256, osVersion: osVersion)
        let store = defaults ?? sharedDefaults
        return store.string(forKey: anePlanVerifiedSHAKey) == expected
            || store.string(forKey: legacyCompanionANEWarmedSHAKey) == expected
    }

    /// Records an affirmative `MLComputePlan` verification (never called from runtime ledger deltas).
    public static func markANEPlanVerified(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) {
        let token = aneVerificationToken(for: sha256, osVersion: osVersion)
        let store = defaults ?? sharedDefaults
        store.removeObject(forKey: anePlanUnsupportedSHAKey)
        store.set(token, forKey: anePlanVerifiedSHAKey)
        store.set(token, forKey: aneVerifiedSHAKey)
    }

    /// True when an affirmative `MLComputePlan` inspection rejected Cohere Nano for this artifact,
    /// OS version, and verification policy version.
    public static func isANEPlanMarkedUnsupported(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        policyVersion: String = NeuralEngineComputePlanInspector.policyVersion,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = aneUnsupportedToken(for: sha256, osVersion: osVersion, policyVersion: policyVersion)
        let store = defaults ?? sharedDefaults
        return store.string(forKey: anePlanUnsupportedSHAKey) == expected
    }

    /// Persists an affirmative `.unsupported` compute plan decision and clears positive markers.
    public static func markANEPlanUnsupported(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        policyVersion: String = NeuralEngineComputePlanInspector.policyVersion,
        defaults: UserDefaults? = nil
    ) {
        clearANEPlanVerification(defaults: defaults)
        clearKeyboardRuntimeWarmup(defaults: defaults)
        let token = aneUnsupportedToken(for: sha256, osVersion: osVersion, policyVersion: policyVersion)
        let store = defaults ?? sharedDefaults
        store.set(token, forKey: anePlanUnsupportedSHAKey)
    }

    /// True when a serialized keyboard load observed a `>= 20 MiB` ANE ledger delta for this artifact & OS.
    public static func isANERuntimeVerified(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = aneVerificationToken(for: sha256, osVersion: osVersion)
        let store = defaults ?? sharedDefaults
        return store.string(forKey: aneRuntimeVerifiedSHAKey) == expected
    }

    /// Records runtime ANE ledger confirmation separately from `MLComputePlan` verification.
    public static func markANERuntimeVerified(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) {
        let token = aneVerificationToken(for: sha256, osVersion: osVersion)
        let store = defaults ?? sharedDefaults
        store.set(token, forKey: aneRuntimeVerifiedSHAKey)
    }

    public static func clearANEPlanVerification(defaults: UserDefaults? = nil) {
        let store = defaults ?? sharedDefaults
        store.removeObject(forKey: anePlanVerifiedSHAKey)
        store.removeObject(forKey: aneVerifiedSHAKey)
        store.removeObject(forKey: legacyCompanionANEWarmedSHAKey)
        store.removeObject(forKey: aneRuntimeVerifiedSHAKey)
        store.removeObject(forKey: anePlanUnsupportedSHAKey)
    }

    /// True when the keyboard extension has already completed E5RT compilation for the current
    /// model, OS, and build, verified by both its sandbox `Library/Caches` marker (which clears if
    /// iOS evicts `Caches`) and the shared App Group token (which clears on model removal/reinstall).
    public static func isKeyboardRuntimeWarmed(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        markerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = keyboardWarmupToken(for: sha256, osVersion: osVersion, build: build)
        let store = defaults ?? sharedDefaults
        guard store.string(forKey: keyboardWarmedTokenKey) == expected else {
            return false
        }
        let url = markerURL ?? defaultKeyboardWarmupMarkerURL
        guard let localToken = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        return localToken.trimmingCharacters(in: .whitespacesAndNewlines) == expected
    }

    /// Shared App Group check used by the companion app to know whether the keyboard extension
    /// has already finished its one-time E5RT optimization for this model, OS, and build.
    public static func isKeyboardWarmupRecorded(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        defaults: UserDefaults? = nil
    ) -> Bool {
        let store = defaults ?? sharedDefaults
        return store.string(forKey: keyboardWarmedTokenKey)
            == keyboardWarmupToken(for: sha256, osVersion: osVersion, build: build)
    }

    /// Records that the keyboard extension finished loading Cohere Nano on Neural Engine for the
    /// current model, OS, and build (both inside the extension's `Library/Caches` and App Group).
    public static func markKeyboardRuntimeWarmed(
        for sha256: String = release.sha256,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        markerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) {
        let token = keyboardWarmupToken(for: sha256, osVersion: osVersion, build: build)
        let url = markerURL ?? defaultKeyboardWarmupMarkerURL
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try? Data(token.utf8).write(to: url, options: .atomic)
        let store = defaults ?? sharedDefaults
        store.set(token, forKey: keyboardWarmedTokenKey)
        store.removeObject(forKey: keyboardWarmupActiveAtKey)
    }

    /// Marks whether the keyboard extension is actively displaying its one-time optimization state
    /// so the companion Scratchpad knows Clear Dictation is already open on screen.
    public static func setKeyboardWarmupInProgress(
        _ active: Bool,
        now: Date = Date(),
        defaults: UserDefaults? = nil
    ) {
        let store = defaults ?? sharedDefaults
        if active {
            store.set(now.timeIntervalSince1970, forKey: keyboardWarmupActiveAtKey)
        } else {
            store.removeObject(forKey: keyboardWarmupActiveAtKey)
        }
    }

    /// True when the keyboard extension recently reported active cold warm-up (auto-expires after 90 s).
    public static func isKeyboardWarmupInProgress(
        now: Date = Date(),
        defaults: UserDefaults? = nil
    ) -> Bool {
        let store = defaults ?? sharedDefaults
        let startedAt = store.double(forKey: keyboardWarmupActiveAtKey)
        guard startedAt > 0 else { return false }
        let elapsed = now.timeIntervalSince1970 - startedAt
        return elapsed >= 0 && elapsed < keyboardWarmupActiveTTL
    }

    /// Marks whether the companion app is actively running a one-time cold Cohere Nano E5RT
    /// compile so the keyboard's optional background `prefill` compile defers instead of piling
    /// onto `ANECompilerService` concurrently.
    public static func setCompanionWarmupInProgress(
        _ active: Bool,
        now: Date = Date(),
        defaults: UserDefaults? = nil
    ) {
        let store = defaults ?? sharedDefaults
        if active {
            store.set(now.timeIntervalSince1970, forKey: companionWarmupActiveAtKey)
        } else {
            store.removeObject(forKey: companionWarmupActiveAtKey)
        }
    }

    /// True when the companion app recently reported an active cold Cohere Nano E5RT compile
    /// (auto-expires after 90 s so a crash or kill can never stall background keyboard warm-up).
    public static func isCompanionWarmupInProgress(
        now: Date = Date(),
        defaults: UserDefaults? = nil
    ) -> Bool {
        let store = defaults ?? sharedDefaults
        let startedAt = store.double(forKey: companionWarmupActiveAtKey)
        guard startedAt > 0 else { return false }
        let elapsed = now.timeIntervalSince1970 - startedAt
        return elapsed >= 0 && elapsed < companionWarmupActiveTTL
    }

    /// Clears recorded keyboard E5RT warm-up state (called when removing or reinstalling the model).
    public static func clearKeyboardRuntimeWarmup(
        markerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) {
        let url = markerURL ?? defaultKeyboardWarmupMarkerURL
        try? FileManager.default.removeItem(at: url)
        let store = defaults ?? sharedDefaults
        store.removeObject(forKey: keyboardWarmedTokenKey)
        store.removeObject(forKey: keyboardWarmupActiveAtKey)
    }

    /// True when the keyboard extension has enough Jetsam budget (`limit >= 131 MB`) and free
    /// headroom (`available >= 58 MB`) to load Cohere Nano safely without risking an OOM kill.
    public static func allowsKeyboardModelLoad(
        snapshot: KeyboardMemorySnapshot? = nil,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        let mem: KeyboardMemorySnapshot
        if let snapshot {
            mem = snapshot
        } else {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            mem = .current()
            #endif
        }
        // Only treat an all-zero telemetry snapshot as unconstrained on macOS/Simulator; on a real
        // iOS device, `available == 0` (even if `task_info` failed) must never bypass Jetsam gating.
        if allowUnconstrainedZeroTelemetry && mem.footprint == 0 && mem.available == 0 {
            return true
        }
        guard mem.available >= minimumKeyboardLoadHeadroom else { return false }
        return !mem.hasTaskVMInfo || mem.limit >= minimumKeyboardProcessLimit
    }

    /// True when the keyboard has enough headroom (`>= 72 MB` free) to kick off Cohere Nano
    /// warm-up immediately alongside `WKWebView` prewarm without risking peak-RAM overlap.
    public static func allowsParallelKeyboardWarmup(
        snapshot: KeyboardMemorySnapshot? = nil,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        let mem: KeyboardMemorySnapshot
        if let snapshot {
            mem = snapshot
        } else {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            mem = .current()
            #endif
        }
        if allowUnconstrainedZeroTelemetry && mem.footprint == 0 && mem.available == 0 {
            return true
        }
        guard mem.available >= minimumKeyboardParallelWarmupHeadroom else { return false }
        return !mem.hasTaskVMInfo || mem.limit >= minimumKeyboardProcessLimit
    }

    /// True when a single-window recording (`<= 35 s`) can safely run through Cohere Nano inside the keyboard.
    public static func allowsKeyboardTranscription(
        audioSeconds: Double,
        snapshot: KeyboardMemorySnapshot? = nil
    ) -> Bool {
        guard audioSeconds >= 0, audioSeconds <= maxKeyboardAudioDuration else { return false }
        return allowsKeyboardChunkedTranscription(audioSeconds: audioSeconds, snapshot: snapshot)
    }

    /// True when a chunked recording of `audioSeconds` (split into `<= 30 s` Core ML windows with
    /// per-chunk KV release) fits safely within the keyboard's live Jetsam headroom.
    public static func allowsKeyboardChunkedTranscription(
        audioSeconds: Double,
        snapshot: KeyboardMemorySnapshot? = nil,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        guard audioSeconds >= 0 else { return false }
        let mem: KeyboardMemorySnapshot
        if let snapshot {
            mem = snapshot
        } else {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            mem = .current()
            #endif
        }
        if allowUnconstrainedZeroTelemetry && mem.footprint == 0 && mem.available == 0 {
            return true
        }
        // Each 30 s Core ML window reuses ~16 MB working memory; total PCM stays ~64 KB/s (budgeted at 128 KB/s).
        let audioHeadroom = UInt64(max(0, audioSeconds) * Double(keyboardAudioCostPerSecondBytes))
        let requiredAvailable = minimumKeyboardTranscribeHeadroom &+ audioHeadroom
        guard mem.available >= requiredAvailable else { return false }
        return !mem.hasTaskVMInfo || mem.limit >= minimumKeyboardProcessLimit
    }

    // MARK: - File & Checksum Utilities

    public static func fileSize(of url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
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
/// Requires two consecutive process-ending loads before setting Cohere Nano aside for 24 hours,
/// and automatically resets when the user installs a new app build so a transient OS kill never
/// permanently locks out the local model.
public struct CohereNanoLoadGuard: Sendable {
    private final class DefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults
        init(_ defaults: UserDefaults) {
            self.defaults = defaults
        }
    }

    private let store: DefaultsBox
    private let keyPrefix: String
    private let currentBuild: String

    public init(
        suiteName: String? = ClearDictationConstants.appGroupID,
        keyPrefix: String = "cleardictation.cohereNano.loadGuard",
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    ) {
        let resolved: UserDefaults
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            resolved = suite
        } else {
            resolved = .standard
        }
        self.store = DefaultsBox(resolved)
        self.keyPrefix = keyPrefix
        self.currentBuild = build
    }

    /// Auto-clears a previous Jetsam interruption after 24 hours so one transient memory spike
    /// doesn't permanently disable Cohere Nano until reinstall.
    public static let interruptionCooldown: TimeInterval = 24 * 60 * 60
    /// Number of consecutive interrupted loads required before pausing Cohere Nano in keyboard.
    public static let interruptionThreshold = 2

    private var defaults: UserDefaults { store.defaults }

    private var loadingKey: String { "\(keyPrefix).loading" }
    private var loadingBuildKey: String { "\(keyPrefix).loadingBuild" }
    private var interruptionsKey: String { "\(keyPrefix).interruptions" }
    private var interruptedKey: String { "\(keyPrefix).interrupted" }
    private var interruptedAtKey: String { "\(keyPrefix).interruptedAt" }
    private var interruptedBuildKey: String { "\(keyPrefix).interruptedBuild" }
    private var diagnosticKey: String { "\(keyPrefix).diagnostic" }
    private var lastFailureDiagnosticKey: String { "\(keyPrefix).lastFailureDiagnostic" }

    public var lastDiagnostic: String? {
        defaults.string(forKey: diagnosticKey)
    }

    public var lastFailureDiagnostic: String? {
        defaults.string(forKey: lastFailureDiagnosticKey)
    }

    public func recordDiagnostic(_ message: String) {
        defaults.set(message, forKey: diagnosticKey)
    }

    /// Persists a failure diagnostic separately so subsequent `Ready (...)` statuses never erase it.
    public func recordFailureDiagnostic(_ message: String) {
        defaults.set(message, forKey: diagnosticKey)
        defaults.set(message, forKey: lastFailureDiagnosticKey)
    }

    public func clearFailureDiagnostic() {
        defaults.removeObject(forKey: lastFailureDiagnosticKey)
    }

    public var lastLoadWasInterrupted: Bool {
        let store = defaults
        guard store.bool(forKey: interruptedKey) else { return false }

        // A new build (or legacy pre-build-tagged lockout) gets a fresh try automatically.
        let storedBuild = store.string(forKey: interruptedBuildKey)
        if !currentBuild.isEmpty, storedBuild != currentBuild {
            clearInterruptionState()
            return false
        }

        let timestamp = store.double(forKey: interruptedAtKey)
        if timestamp > 0, Date().timeIntervalSince1970 - timestamp >= Self.interruptionCooldown {
            clearInterruptionState()
            return false
        }
        return true
    }

    /// Call once on keyboard extension launch to count any lingering `loading` flag from a terminated process.
    public func noteLaunch() {
        let store = defaults
        guard store.bool(forKey: loadingKey) else { return }
        let recordedLoadingBuild = store.string(forKey: loadingBuildKey)
        store.set(false, forKey: loadingKey)
        store.removeObject(forKey: loadingBuildKey)
        // Do not attribute an interrupted load from an older app build to a freshly updated build.
        if !currentBuild.isEmpty, let recordedLoadingBuild, !recordedLoadingBuild.isEmpty, recordedLoadingBuild != currentBuild {
            clearInterruptionState()
            return
        }
        let count = store.integer(forKey: interruptionsKey) + 1
        store.set(count, forKey: interruptionsKey)
        if count >= Self.interruptionThreshold {
            store.set(true, forKey: interruptedKey)
            store.set(Date().timeIntervalSince1970, forKey: interruptedAtKey)
            store.set(currentBuild, forKey: interruptedBuildKey)
        }
    }

    public func beginLoad() {
        let store = defaults
        store.set(true, forKey: loadingKey)
        if !currentBuild.isEmpty {
            store.set(currentBuild, forKey: loadingBuildKey)
        }
    }

    /// Clears the in-flight `loading` flag when the keyboard dismisses cleanly so a routine iOS
    /// background extension termination afterward is not misclassified as a Jetsam OOM crash.
    public func markCleanDismissal() {
        let store = defaults
        store.set(false, forKey: loadingKey)
        store.removeObject(forKey: loadingBuildKey)
    }

    public func finishLoad(succeeded: Bool) {
        let store = defaults
        store.set(false, forKey: loadingKey)
        store.removeObject(forKey: loadingBuildKey)
        if succeeded {
            clearInterruptionState()
        }
    }

    public func reset(clearFailureDiagnostic: Bool = true) {
        let store = defaults
        store.removeObject(forKey: loadingKey)
        store.removeObject(forKey: loadingBuildKey)
        store.removeObject(forKey: diagnosticKey)
        if clearFailureDiagnostic {
            store.removeObject(forKey: lastFailureDiagnosticKey)
        }
        clearInterruptionState()
    }

    private func clearInterruptionState() {
        let store = defaults
        store.removeObject(forKey: interruptionsKey)
        store.removeObject(forKey: interruptedKey)
        store.removeObject(forKey: interruptedAtKey)
        store.removeObject(forKey: interruptedBuildKey)
    }
}
