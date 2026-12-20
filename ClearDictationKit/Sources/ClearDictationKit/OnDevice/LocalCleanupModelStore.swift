import CryptoKit
import Darwin
import Foundation

/// Shared App Group storage, hardware/Jetsam gates, and crash guard for Clear Dictation's
/// custom on-device English cleanup & contextual-dictionary LLM (`LFM3-1.7B mixed_8_4`, 100% ANE).
///
/// The companion app downloads and compiles `.mlpackage` -> `.mlmodelc` (and builds the
/// mmap-backed `tokenizer.bin` cache) into the shared App Group; the keyboard extension only
/// loads pre-compiled bundles (zero network, zero Core ML compilation, zero JSON parse spikes).
public enum LocalCleanupModelStore {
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

        public var isDownloadConfigured: Bool {
            bytes > 0 && sha256.count == 64 && sha256.allSatisfy(\.isHexDigit)
        }

        public var downloadURL: URL {
            URL(string: "https://github.com/wehbs/ClearDictation/releases/download/\(tag)/\(asset)")!
        }

        public var compiledModelName: String {
            let prefix = sha256.prefix(16)
            return prefix.isEmpty ? fallbackCompiledModelName : "ClearLocalCleanup.\(prefix).mlmodelc"
        }
    }

    /// Release manifest for the `LFM3-1.7B mixed_8_4` QAT v3 Multi-Function (`prefill64` + `decode`)
    /// 100%-ANE cleanup bundle with grounded per-span contextual dictionary (`span_direct` contract).
    public static let release = Release(
        tag: "clear-local-v3",
        asset: "ClearDictationLocal-v3-mixed84-fast.zip",
        bytes: 1_192_925_992,
        sha256: "220723a2d71bbbdea6b6ff10302f17302f24ff154d09d1d76ae6d9f84166f251"
    )

    public static let folderName = "clear-local-v3"
    public static let legacyFolderNames = ["clear-local-v1", "clear-local-v2"]
    public static let modelPackageName = "ClearLocalCleanup.mlpackage"
    public static let fallbackCompiledModelName = "ClearLocalCleanup.mlmodelc"
    public static let rawExportCompiledModelName = "model.mlmodelc"
    public static let embedTokensName = "embed_tokens.int8"
    public static let embedScalesName = "embed_scales.fp16"
    public static let ropeCosFullName = "rope_cos_full.fp16"
    public static let ropeSinFullName = "rope_sin_full.fp16"
    public static let ropeCosSlidingName = "rope_cos_sliding.fp16"
    public static let ropeSinSlidingName = "rope_sin_sliding.fp16"
    public static let tokenizerName = "tokenizer.json"
    public static let tokenizerCacheName = "tokenizer.bin"
    public static let metadataName = "meta.json"
    public static let licensesName = "LICENSES.md"
    public static let completeMarker = ".complete"
    public static let localDevMarkerPrefix = "local:"

    public static let sidecarFiles = [
        embedTokensName,
        embedScalesName,
        ropeCosFullName,
        ropeSinFullName,
        ropeCosSlidingName,
        ropeSinSlidingName,
    ]

    public static let requiredFiles = sidecarFiles + [
        tokenizerName,
        metadataName,
    ]

    public static let archiveEntries = [
        modelPackageName,
        licensesName,
    ] + requiredFiles

    public static var modelsRoot: URL {
        if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ClearDictationConstants.appGroupID
        ) {
            return container.appendingPathComponent("CleanupModels", isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("ClearDictation", isDirectory: true)
            .appendingPathComponent("CleanupModels", isDirectory: true)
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
        public let model: URL
        public let embedTokens: URL
        public let embedScales: URL
        public let ropeCosFull: URL
        public let ropeSinFull: URL
        public let ropeCosSliding: URL
        public let ropeSinSliding: URL
        public let tokenizer: URL
        public let tokenizerCache: URL?
        public let metadata: URL
        public let licenses: URL?
        public let marker: String

        public init(
            directory: URL,
            model: URL,
            embedTokens: URL,
            embedScales: URL,
            ropeCosFull: URL,
            ropeSinFull: URL,
            ropeCosSliding: URL,
            ropeSinSliding: URL,
            tokenizer: URL,
            tokenizerCache: URL?,
            metadata: URL,
            licenses: URL?,
            marker: String
        ) {
            self.directory = directory
            self.model = model
            self.embedTokens = embedTokens
            self.embedScales = embedScales
            self.ropeCosFull = ropeCosFull
            self.ropeSinFull = ropeSinFull
            self.ropeCosSliding = ropeCosSliding
            self.ropeSinSliding = ropeSinSliding
            self.tokenizer = tokenizer
            self.tokenizerCache = tokenizerCache
            self.metadata = metadata
            self.licenses = licenses
            self.marker = marker
        }
    }

    public static func installed(
        in directory: URL = directory,
        release: Release = release,
        requiresMarker: Bool = true
    ) -> Installed? {
        let fm = FileManager.default
        let markerValue: String
        if requiresMarker {
            guard let rawMarker = try? String(
                contentsOf: directory.appendingPathComponent(completeMarker),
                encoding: .utf8
            ) else {
                return nil
            }
            let trimmed = rawMarker.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesRelease = !release.sha256.isEmpty && trimmed == release.sha256
            let matchesLocalDev = trimmed.hasPrefix(localDevMarkerPrefix) && trimmed.count > localDevMarkerPrefix.count
            guard matchesRelease || matchesLocalDev else {
                return nil
            }
            markerValue = trimmed
        } else {
            let rawMarker = (try? String(
                contentsOf: directory.appendingPathComponent(completeMarker),
                encoding: .utf8
            ))?.trimmingCharacters(in: .whitespacesAndNewlines)
            markerValue = (rawMarker?.isEmpty == false) ? rawMarker! : "unmarked"
        }

        let allowFallbackModel = !requiresMarker || markerValue.hasPrefix(localDevMarkerPrefix)
        guard let modelURL = resolveCompiledModel(
            pinned: release.compiledModelName,
            in: directory,
            allowFallback: allowFallbackModel,
            fm: fm
        ) else {
            return nil
        }

        for name in sidecarFiles + [metadataName] {
            guard isRegularFile(directory.appendingPathComponent(name), fm) else { return nil }
        }

        // Accept either `<dir>/tokenizer.json` or raw-export `<dir>/tokenizer/tokenizer.json`.
        let rootTokenizer = directory.appendingPathComponent(tokenizerName)
        let nestedTokenizer = directory
            .appendingPathComponent("tokenizer", isDirectory: true)
            .appendingPathComponent(tokenizerName)
        let tokenizerURL: URL
        if isRegularFile(rootTokenizer, fm) {
            tokenizerURL = rootTokenizer
        } else if isRegularFile(nestedTokenizer, fm) {
            tokenizerURL = nestedTokenizer
        } else {
            return nil
        }

        let cacheURL = directory.appendingPathComponent(tokenizerCacheName)
        let resolvedCache = isRegularFile(cacheURL, fm) ? cacheURL : nil
        let licensesURL = directory.appendingPathComponent(licensesName)
        let resolvedLicenses = isRegularFile(licensesURL, fm) ? licensesURL : nil

        return Installed(
            directory: directory,
            model: modelURL,
            embedTokens: directory.appendingPathComponent(embedTokensName),
            embedScales: directory.appendingPathComponent(embedScalesName),
            ropeCosFull: directory.appendingPathComponent(ropeCosFullName),
            ropeSinFull: directory.appendingPathComponent(ropeSinFullName),
            ropeCosSliding: directory.appendingPathComponent(ropeCosSlidingName),
            ropeSinSliding: directory.appendingPathComponent(ropeSinSlidingName),
            tokenizer: tokenizerURL,
            tokenizerCache: resolvedCache,
            metadata: directory.appendingPathComponent(metadataName),
            licenses: resolvedLicenses,
            marker: markerValue
        )
    }

    public static func isInstalled(
        in directory: URL = directory,
        release: Release = release,
        requiresMarker: Bool = true
    ) -> Bool {
        installed(in: directory, release: release, requiresMarker: requiresMarker) != nil
    }

    // MARK: - Hardware & Keyboard Memory Gates

    /// 8 GB+ iPhones only inside the keyboard extension to stay clear of 6 GB jetsam limits.
    public static let minimumKeyboardPhysicalMemory: UInt64 = CohereNanoModelStore.minimumKeyboardPhysicalMemory

    /// Minimum keyboard process limit (`131 MB`), matching Cohere Nano.
    public static let minimumKeyboardProcessLimit: UInt64 = CohereNanoModelStore.minimumKeyboardProcessLimit

    /// Free headroom required to load `LocalCleanupRuntime` inside the keyboard extension:
    /// 100% of weights stay in `ledger_tag_neural_nofootprint` (off-Jetsam), embeddings + `tokenizer.bin`
    /// are read-only clean mmap pages, and working buffers (~12.5 MB) allocate per-call inside `autoreleasepool`.
    public static let minimumKeyboardLoadHeadroom: UInt64 = 44 << 20

    /// Free headroom (`72 MB`) below which Cohere Nano is evicted before loading Clear Local so
    /// cold E5RT compilation or warm loading never overlaps peak memory inside the keyboard extension.
    public static let minimumKeyboardCoResidentHeadroom: UInt64 = 72 << 20

    /// Free headroom required to execute a cleanup call (12.5 MB KV/conv buffers + ~11.5 MB margin).
    public static let minimumKeyboardCleanupHeadroom: UInt64 = 24 << 20

    /// Minimum Neural Engine ledger delta confirming Core ML loaded onto ANE rather than CPU.
    public static let minimumNeuralEngineLedgerDelta: UInt64 = 100 << 20

    public static func isKeyboardEligible(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        physicalMemory >= minimumKeyboardPhysicalMemory
    }

    public static func allowsKeyboardModelLoad(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot? = nil
    ) -> Bool {
        let mem: CohereNanoModelStore.KeyboardMemorySnapshot
        if let snapshot {
            mem = snapshot
        } else {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            mem = .current()
            #endif
        }
        guard !(mem.footprint == 0 && mem.available == 0) else { return true }
        return mem.limit >= minimumKeyboardProcessLimit && mem.available >= minimumKeyboardLoadHeadroom
    }

    public static func allowsKeyboardCleanup(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot? = nil
    ) -> Bool {
        let mem: CohereNanoModelStore.KeyboardMemorySnapshot
        if let snapshot {
            mem = snapshot
        } else {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            mem = .current()
            #endif
        }
        guard !(mem.footprint == 0 && mem.available == 0) else { return true }
        return mem.limit >= minimumKeyboardProcessLimit && mem.available >= minimumKeyboardCleanupHeadroom
    }

    // MARK: - ANE Verification & Crash Guard Tokens

    private static let aneVerifiedTokenKey = "cleardictation.localCleanup.aneVerifiedToken"
    private static let keyboardWarmedTokenKey = "cleardictation.localCleanup.keyboardWarmedToken"
    private static let keyboardWarmupMarkerFilename = "cleardictation.localCleanup.e5rt-warmed.txt"
    public static let loadGuardKeyPrefix = "cleardictation.localCleanup.loadGuard"

    public static func makeLoadGuard(
        suiteName: String? = ClearDictationConstants.appGroupID,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    ) -> CohereNanoLoadGuard {
        CohereNanoLoadGuard(
            suiteName: suiteName,
            keyPrefix: loadGuardKeyPrefix,
            build: build
        )
    }

    public static func activeMarkerToken(
        in directory: URL = directory,
        release: Release = release
    ) -> String {
        if let raw = try? String(
            contentsOf: directory.appendingPathComponent(completeMarker),
            encoding: .utf8
        ) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return release.sha256.isEmpty ? "unconfigured" : release.sha256
    }

    public static func aneVerificationToken(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString
    ) -> String {
        let resolvedMarker = marker ?? activeMarkerToken()
        return "\(resolvedMarker)|\(osVersion)"
    }

    public static func keyboardWarmupToken(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        binaryUUID: String? = nil
    ) -> String {
        let resolvedMarker = marker ?? activeMarkerToken()
        let resolvedUUID = binaryUUID ?? CohereNanoModelStore.currentKeyboardBinaryUUID
        if let resolvedUUID, !resolvedUUID.isEmpty {
            return "\(resolvedMarker)|\(osVersion)|\(build)|\(resolvedUUID)"
        }
        return "\(resolvedMarker)|\(osVersion)|\(build)"
    }

    public static var defaultKeyboardWarmupMarkerURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(keyboardWarmupMarkerFilename, isDirectory: false)
    }

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard
    }

    public static func isANEPlanVerified(
        for marker: String? = nil,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let store = defaults ?? sharedDefaults
        return store.string(forKey: aneVerifiedTokenKey) == aneVerificationToken(for: marker)
    }

    public static func markANEPlanVerified(
        for marker: String? = nil,
        defaults: UserDefaults? = nil
    ) {
        let store = defaults ?? sharedDefaults
        store.set(aneVerificationToken(for: marker), forKey: aneVerifiedTokenKey)
    }

    public static func clearANEPlanVerification(defaults: UserDefaults? = nil) {
        let store = defaults ?? sharedDefaults
        store.removeObject(forKey: aneVerifiedTokenKey)
    }

    public static func isKeyboardRuntimeWarmed(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        markerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = keyboardWarmupToken(for: marker, osVersion: osVersion, build: build)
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

    public static func isKeyboardWarmupRecorded(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        defaults: UserDefaults? = nil
    ) -> Bool {
        let store = defaults ?? sharedDefaults
        return store.string(forKey: keyboardWarmedTokenKey)
            == keyboardWarmupToken(for: marker, osVersion: osVersion, build: build)
    }

    public static func markKeyboardRuntimeWarmed(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        markerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) {
        let token = keyboardWarmupToken(for: marker, osVersion: osVersion, build: build)
        let url = markerURL ?? defaultKeyboardWarmupMarkerURL
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try? Data(token.utf8).write(to: url, options: .atomic)
        let store = defaults ?? sharedDefaults
        store.set(token, forKey: keyboardWarmedTokenKey)
    }

    public static func clearKeyboardRuntimeWarmup(
        markerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) {
        let url = markerURL ?? defaultKeyboardWarmupMarkerURL
        try? FileManager.default.removeItem(at: url)
        let store = defaults ?? sharedDefaults
        store.removeObject(forKey: keyboardWarmedTokenKey)
    }

    private static func resolveCompiledModel(
        pinned: String,
        in directory: URL,
        allowFallback: Bool,
        fm: FileManager
    ) -> URL? {
        let pinnedURL = directory.appendingPathComponent(pinned, isDirectory: true)
        if isDirectory(pinnedURL, fm) { return pinnedURL }
        guard allowFallback else { return nil }
        for candidate in [fallbackCompiledModelName, rawExportCompiledModelName] {
            let url = directory.appendingPathComponent(candidate, isDirectory: true)
            if isDirectory(url, fm) { return url }
        }
        return nil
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
