import CryptoKit
import Darwin
import Foundation
import os

/// Shared App Group storage, hardware/Jetsam gates, and crash guard for Clear Dictation's
/// custom on-device English cleanup & contextual-dictionary LLM (`LFM3-1.7B LUT6/INT8`, 100% ANE).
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

    /// Release manifest for the `LFM3-1.7B` v4.2 (`soup_r2r5_r3ep10_lut6`: `LUT6 g=16` FFN + `INT8`
    /// attention/conv/LM-head/deduped `embed_tokens.int8`, 48k vocab, `1024`-token context)
    /// Multi-Function (`prefill64` + `decode`) 100%-ANE cleanup bundle (`span_direct` contract).
    public static let release = Release(
        tag: "clear-local-v4",
        asset: "ClearDictationLocal-v4.2-lut6-1024-dedup.zip",
        bytes: 1_226_247_758,
        sha256: "107a0a66cd4ccf834e3ddf88bd1d5b3b10555af0e827f8a5c269ca5be05b8b22"
    )

    public enum EmbedDType: String, Codable, Equatable, Sendable {
        case int8
        case int4

        public var fileName: String {
            switch self {
            case .int8: LocalCleanupModelStore.embedTokensName
            case .int4: LocalCleanupModelStore.embedTokensInt4Name
            }
        }
    }

    public static let folderName = "clear-local-v4"
    public static let legacyFolderNames = ["clear-local-v1", "clear-local-v2", "clear-local-v3"]
    public static let modelPackageName = "ClearLocalCleanup.mlpackage"
    public static let fallbackCompiledModelName = "ClearLocalCleanup.mlmodelc"
    public static let rawExportCompiledModelName = "model.mlmodelc"
    public static let embedTokensName = "embed_tokens.int8"
    public static let embedTokensInt4Name = "embed_tokens.int4"
    public static let embedDedupManifestName = "embed_dedup_manifest.json"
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
        embedTokensInt4Name,
        embedDedupManifestName,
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

    private struct StoreMetadata: Decodable {
        let modelType: String?
        let hasSlidingAttention: Bool?
        let embedDType: String?
        let prefillChunkLen: Int?

        enum CodingKeys: String, CodingKey {
            case modelType = "model_type"
            case hasSlidingAttention = "has_sliding_attention"
            case embedDType = "embed_dtype"
            case prefillChunkLen = "prefill_chunk_len"
        }
    }

    internal struct ResolvedSidecars: Equatable, Sendable {
        let embedTokens: URL
        let embedDType: EmbedDType
        let embedScales: URL
        let ropeCosFull: URL
        let ropeSinFull: URL
        let ropeCosSliding: URL?
        let ropeSinSliding: URL?
        let metadata: URL
    }

    /// Returns `true` when `meta.json` declares a multi-token prefill chunk (`prefill_chunk_len > 1`).
    public static func metadataDeclaresPrefillChunk(at metadataURL: URL) -> Bool {
        guard let data = try? Data(contentsOf: metadataURL),
              let meta = try? JSONDecoder().decode(StoreMetadata.self, from: data),
              let chunkLen = meta.prefillChunkLen else {
            return false
        }
        return chunkLen > 1
    }

    internal static func resolveSidecars(
        in directory: URL,
        fm: FileManager = .default
    ) -> ResolvedSidecars? {
        let metadataURL = directory.appendingPathComponent(metadataName)
        let embedScalesURL = directory.appendingPathComponent(embedScalesName)
        let ropeCosFullURL = directory.appendingPathComponent(ropeCosFullName)
        let ropeSinFullURL = directory.appendingPathComponent(ropeSinFullName)
        guard isRegularFile(metadataURL, fm),
              isRegularFile(embedScalesURL, fm),
              isRegularFile(ropeCosFullURL, fm),
              isRegularFile(ropeSinFullURL, fm) else {
            return nil
        }

        let meta: StoreMetadata? = (try? Data(contentsOf: metadataURL))
            .flatMap { try? JSONDecoder().decode(StoreMetadata.self, from: $0) }

        let int8URL = directory.appendingPathComponent(embedTokensName)
        let int4URL = directory.appendingPathComponent(embedTokensInt4Name)
        let hasInt8 = isRegularFile(int8URL, fm)
        let hasInt4 = isRegularFile(int4URL, fm)

        let resolvedEmbedURL: URL
        let resolvedEmbedDType: EmbedDType
        if let declaredDType = meta?.embedDType {
            switch declaredDType {
            case EmbedDType.int4.rawValue:
                guard hasInt4 else { return nil }
                resolvedEmbedURL = int4URL
                resolvedEmbedDType = .int4
            case EmbedDType.int8.rawValue:
                guard hasInt8 else { return nil }
                resolvedEmbedURL = int8URL
                resolvedEmbedDType = .int8
            default:
                return nil
            }
        } else if hasInt8 {
            resolvedEmbedURL = int8URL
            resolvedEmbedDType = .int8
        } else if hasInt4 {
            resolvedEmbedURL = int4URL
            resolvedEmbedDType = .int4
        } else {
            return nil
        }

        let requiresSlidingRope: Bool
        if let hasSliding = meta?.hasSlidingAttention {
            requiresSlidingRope = hasSliding
        } else if meta?.modelType == "lfm2" {
            requiresSlidingRope = false
        } else {
            requiresSlidingRope = true
        }

        let cosSlidingURL = directory.appendingPathComponent(ropeCosSlidingName)
        let sinSlidingURL = directory.appendingPathComponent(ropeSinSlidingName)
        let hasBothSliding = isRegularFile(cosSlidingURL, fm) && isRegularFile(sinSlidingURL, fm)
        if requiresSlidingRope && !hasBothSliding {
            return nil
        }

        return ResolvedSidecars(
            embedTokens: resolvedEmbedURL,
            embedDType: resolvedEmbedDType,
            embedScales: embedScalesURL,
            ropeCosFull: ropeCosFullURL,
            ropeSinFull: ropeSinFullURL,
            ropeCosSliding: hasBothSliding ? cosSlidingURL : nil,
            ropeSinSliding: hasBothSliding ? sinSlidingURL : nil,
            metadata: metadataURL
        )
    }

    public struct Installed: Equatable, Sendable {
        public let directory: URL
        public let model: URL
        public let embedTokens: URL
        public let embedDType: EmbedDType
        public let embedScales: URL
        public let ropeCosFull: URL
        public let ropeSinFull: URL
        public let ropeCosSliding: URL?
        public let ropeSinSliding: URL?
        public let tokenizer: URL
        public let tokenizerCache: URL?
        public let metadata: URL
        public let licenses: URL?
        public let marker: String

        public init(
            directory: URL,
            model: URL,
            embedTokens: URL,
            embedDType: EmbedDType = .int8,
            embedScales: URL,
            ropeCosFull: URL,
            ropeSinFull: URL,
            ropeCosSliding: URL?,
            ropeSinSliding: URL?,
            tokenizer: URL,
            tokenizerCache: URL?,
            metadata: URL,
            licenses: URL?,
            marker: String
        ) {
            self.directory = directory
            self.model = model
            self.embedTokens = embedTokens
            self.embedDType = embedDType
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

        guard let sidecars = resolveSidecars(in: directory, fm: fm) else {
            return nil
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
            embedTokens: sidecars.embedTokens,
            embedDType: sidecars.embedDType,
            embedScales: sidecars.embedScales,
            ropeCosFull: sidecars.ropeCosFull,
            ropeSinFull: sidecars.ropeSinFull,
            ropeCosSliding: sidecars.ropeCosSliding,
            ropeSinSliding: sidecars.ropeSinSliding,
            tokenizer: tokenizerURL,
            tokenizerCache: resolvedCache,
            metadata: sidecars.metadata,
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

    /// Free headroom (`72 MB`) below which Cohere Nano is evicted before a **cold** Clear Local E5RT
    /// compile (or before speculative parallel warmups) so compiler peaks never overlap in RAM.
    public static let minimumKeyboardCoResidentHeadroom: UInt64 = 72 << 20

    /// Free headroom (`56 MB`) required to keep Cohere Nano co-resident during a **warm** Clear Local
    /// load (`44 MB` load headroom + `12 MB` co-residency margin). Above `56 MB` free, warm reloads
    /// and background recording-time prewarms co-exist with Cohere Nano instead of ping-pong evicting it.
    public static let minimumKeyboardWarmCoResidentHeadroom: UInt64 = 56 << 20

    /// Free headroom required to execute a cleanup call (22 MB 1024-ctx KV/conv buffers + 10 MB margin).
    public static let minimumKeyboardCleanupHeadroom: UInt64 = 32 << 20

    /// Minimum free headroom (`56 MB`: `24 MB` for deferred `WKWebView` boot + `32 MB` cleanup
    /// floor) required to retain a freshly compiled Clear Local runtime in RAM if a memory warning
    /// fired during cold E5RT warmup.
    public static let minimumRetainAfterWarningHeadroom: UInt64 =
        CohereNanoModelStore.minimumKeyboardAvailableMemory
        + minimumKeyboardCleanupHeadroom

    /// Minimum Neural Engine ledger delta confirming Core ML loaded onto ANE rather than CPU.
    public static let minimumNeuralEngineLedgerDelta: UInt64 = 100 << 20

    /// Conservative isolated ANE floor (`600 MiB`, `174 MiB` above Cohere Nano's `426 MiB` ANE footprint)
    /// for standard `LFM3-1.7B` bundles when no peer model is resident.
    public static let defaultIsolatedNeuralBytes: UInt64 = 600 << 20

    /// Margin added above the isolated floor when Cohere Nano (`~426 MiB`) is co-resident (`1050 MiB`
    /// for standard bundles, well below the observed `2381 MiB` v4.2 co-resident footprint).
    public static let coResidentPeerMarginBytes: UInt64 = 450 << 20

    private static let cachedCompiledModelBytes = OSAllocatedUnfairLock<(marker: String, path: String, bytes: Int64)?>(initialState: nil)

    public static func isolatedNeuralFloor(modelBytes: Int64? = nil) -> UInt64 {
        guard let modelBytes, modelBytes > 0 else {
            return defaultIsolatedNeuralBytes
        }
        let halfModel = UInt64(modelBytes) / 2
        return min(defaultIsolatedNeuralBytes, max(minimumNeuralEngineLedgerDelta, halfModel))
    }

    /// Computes Clear Local's isolated ANE residency floor from the installed compiled model size,
    /// caching the directory measurement per artifact marker so warm reloads avoid repeated walks.
    public static func isolatedNeuralFloor(for installed: Installed) -> UInt64 {
        let modelPath = installed.model.path
        let bytes: Int64
        if let cached = cachedCompiledModelBytes.withLock({ $0 }),
           cached.marker == installed.marker,
           cached.path == modelPath {
            bytes = cached.bytes
        } else {
            let measured = CohereNanoModelStore.bytesOnDisk(at: installed.model)
            cachedCompiledModelBytes.withLock { $0 = (installed.marker, modelPath, measured) }
            bytes = measured
        }
        return isolatedNeuralFloor(modelBytes: bytes > 0 ? bytes : nil)
    }

    /// Co-resident ANE floor for Clear Local when Cohere Nano is resident. Disabled (`nil`) if a small
    /// dev export's isolated floor is `< 500 MiB` so small models always verify via peer eviction instead.
    public static func coResidentNeuralFloor(isolatedFloor: UInt64 = defaultIsolatedNeuralBytes) -> UInt64? {
        guard isolatedFloor >= (500 << 20) else { return nil }
        return isolatedFloor &+ coResidentPeerMarginBytes
    }

    /// Confirms Neural Engine placement after loading `LocalCleanupRuntime` by delegating to the
    /// shared `NeuralEnginePlacementVerifier` policy (preserving v4.2 compatibility).
    public static func isNeuralEngineLedgerConfirmed(
        before preMem: CohereNanoModelStore.KeyboardMemorySnapshot,
        after postMem: CohereNanoModelStore.KeyboardMemorySnapshot,
        anePlanVerified: Bool = false,
        aneRuntimeVerified: Bool = false,
        peerResident: Bool = false,
        peerIsIdle: Bool = true,
        peerRecentlyEvicted: Bool = false,
        observedNonZeroLedgerOnOS: Bool = false,
        isolatedFloor: UInt64 = defaultIsolatedNeuralBytes,
        enforceOnHardware: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return false
            #else
            return true
            #endif
        }()
    ) -> Bool {
        NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: preMem,
            after: postMem,
            minDelta: minimumNeuralEngineLedgerDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentNeuralFloor(isolatedFloor: isolatedFloor),
            peerResident: peerResident,
            peerIsIdle: peerIsIdle,
            peerRecentlyEvicted: peerRecentlyEvicted,
            hasTrustedPlan: anePlanVerified,
            hasRuntimeVerification: aneRuntimeVerified,
            observedNonZeroLedgerOnOS: observedNonZeroLedgerOnOS,
            allowOnDemandComputePlan: false,
            enforceOnHardware: enforceOnHardware
        ).isAccepted
    }

    public static func isKeyboardEligible() -> Bool {
        DeviceHardwareProfile.isCurrentDeviceOnDeviceModelEligible
    }

    public static func isKeyboardEligible(
        physicalMemory: UInt64
    ) -> Bool {
        physicalMemory >= minimumKeyboardPhysicalMemory
    }

    public static func allowsKeyboardModelLoad(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot? = nil,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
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
        if allowUnconstrainedZeroTelemetry && mem.footprint == 0 && mem.available == 0 {
            return true
        }
        guard mem.available >= minimumKeyboardLoadHeadroom else { return false }
        return !mem.hasTaskVMInfo || mem.limit >= minimumKeyboardProcessLimit
    }

    /// True when the keyboard has enough headroom (`>= 56 MB` free, `>= 131 MB` process limit) to
    /// warm-load or speculatively prewarm Clear Local alongside a resident peer without evicting it.
    public static func allowsKeyboardWarmCoResidentLoad(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot? = nil,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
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
        if allowUnconstrainedZeroTelemetry && mem.footprint == 0 && mem.available == 0 {
            return true
        }
        guard mem.available >= minimumKeyboardWarmCoResidentHeadroom else { return false }
        return !mem.hasTaskVMInfo || mem.limit >= minimumKeyboardProcessLimit
    }

    /// True when the keyboard is idle with sufficient headroom (`>= 72 MB` free, `>= 131 MB`
    /// process limit) to compile the deferred `prefill` function in the background after `decode`
    /// has already warmed without approaching the keyboard Jetsam ceiling.
    public static func allowsKeyboardBackgroundPrefillCompile(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot? = nil,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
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
        if allowUnconstrainedZeroTelemetry && mem.footprint == 0 && mem.available == 0 {
            return true
        }
        guard mem.available >= minimumKeyboardCoResidentHeadroom else { return false }
        return !mem.hasTaskVMInfo || mem.limit >= minimumKeyboardProcessLimit
    }

    /// True when a Clear Local load should evict idle peers (Cohere Nano) before loading:
    /// - Always on a cold E5RT compile (`isColdCompile == true`) to keep peak compiler RAM safe.
    /// - On warm loads only when available headroom falls below `minimumKeyboardWarmCoResidentHeadroom`
    ///   (`56 MB`), preventing needless Cohere ↔ Clear Local ping-pong at `56–71 MB` free.
    public static func shouldEvictPeerBeforeLoad(
        isColdCompile: Bool,
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        if isColdCompile {
            return true
        }
        if allowUnconstrainedZeroTelemetry && snapshot.footprint == 0 && snapshot.available == 0 {
            return false
        }
        return !allowsKeyboardModelLoad(
            snapshot: snapshot,
            allowUnconstrainedZeroTelemetry: allowUnconstrainedZeroTelemetry
        ) || snapshot.available < minimumKeyboardWarmCoResidentHeadroom
    }

    public static func allowsKeyboardCleanup(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot? = nil,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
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
        if allowUnconstrainedZeroTelemetry && mem.footprint == 0 && mem.available == 0 {
            return true
        }
        guard mem.available >= minimumKeyboardCleanupHeadroom else { return false }
        return !mem.hasTaskVMInfo || mem.limit >= minimumKeyboardProcessLimit
    }

    /// True when post-compile keyboard headroom (`>= 56 MB` free, `>= 131 MB` process limit) is
    /// sufficient to keep Clear Local resident in RAM after a memory warning fired mid-compile.
    /// When `false`, the on-disk E5RT cache still succeeds warmup and the in-RAM handle releases.
    public static func canRetainRuntimeAfterMemoryWarning(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot? = nil,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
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
        if allowUnconstrainedZeroTelemetry && mem.footprint == 0 && mem.available == 0 {
            return true
        }
        guard mem.available >= minimumRetainAfterWarningHeadroom else { return false }
        return !mem.hasTaskVMInfo || mem.limit >= minimumKeyboardProcessLimit
    }

    // MARK: - ANE Verification & Crash Guard Tokens

    private static let aneVerifiedTokenKey = "cleardictation.localCleanup.aneVerifiedToken"
    private static let anePlanVerifiedTokenKey = "cleardictation.localCleanup.anePlanVerifiedToken"
    private static let legacyCompanionANEWarmedTokenKey = "cleardictation.localCleanup.aneWarmedToken"
    private static let aneRuntimeVerifiedTokenKey = "cleardictation.localCleanup.aneRuntimeVerifiedToken"
    private static let anePlanUnsupportedTokenKey = "cleardictation.localCleanup.anePlanUnsupportedToken"
    private static let keyboardWarmedTokenKey = "cleardictation.localCleanup.keyboardWarmedToken"
    private static let keyboardWarmupMarkerFilename = "cleardictation.localCleanup.e5rt-warmed.txt"
    private static let keyboardPrefillWarmedTokenKey = "cleardictation.localCleanup.keyboardPrefillWarmedToken"
    private static let keyboardPrefillWarmupMarkerFilename = "cleardictation.localCleanup.prefill-e5rt-warmed.txt"
    private static let keyboardPrefillWarmupActiveAtKey = "cleardictation.localCleanup.keyboardPrefillWarmupActiveAt"
    private static let keyboardPrefillWarmupActiveTTL: TimeInterval = 90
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

    public static func aneUnsupportedToken(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        policyVersion: String = NeuralEngineComputePlanInspector.policyVersion
    ) -> String {
        let resolvedMarker = marker ?? activeMarkerToken()
        return "\(resolvedMarker)|\(osVersion)|\(policyVersion)"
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

    public static var defaultKeyboardPrefillWarmupMarkerURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(keyboardPrefillWarmupMarkerFilename, isDirectory: false)
    }

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard
    }

    /// True when an actual `MLComputePlan` inspection verified Clear Local for this artifact & OS.
    /// Reads through the untainted legacy companion `aneWarmedToken` key for seamless upgrade migration.
    public static func isANEPlanVerified(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = aneVerificationToken(for: marker, osVersion: osVersion)
        let store = defaults ?? sharedDefaults
        return store.string(forKey: anePlanVerifiedTokenKey) == expected
            || store.string(forKey: legacyCompanionANEWarmedTokenKey) == expected
    }

    /// Records an affirmative `MLComputePlan` verification (never called from runtime ledger deltas).
    public static func markANEPlanVerified(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) {
        let token = aneVerificationToken(for: marker, osVersion: osVersion)
        let store = defaults ?? sharedDefaults
        store.removeObject(forKey: anePlanUnsupportedTokenKey)
        store.set(token, forKey: anePlanVerifiedTokenKey)
        store.set(token, forKey: aneVerifiedTokenKey)
    }

    /// True when an affirmative `MLComputePlan` inspection rejected Clear Local for this artifact,
    /// OS version, and verification policy version.
    public static func isANEPlanMarkedUnsupported(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        policyVersion: String = NeuralEngineComputePlanInspector.policyVersion,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = aneUnsupportedToken(for: marker, osVersion: osVersion, policyVersion: policyVersion)
        let store = defaults ?? sharedDefaults
        return store.string(forKey: anePlanUnsupportedTokenKey) == expected
    }

    /// Persists an affirmative `.unsupported` compute plan decision and clears positive markers.
    public static func markANEPlanUnsupported(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        policyVersion: String = NeuralEngineComputePlanInspector.policyVersion,
        defaults: UserDefaults? = nil
    ) {
        clearANEPlanVerification(defaults: defaults)
        clearKeyboardRuntimeWarmup(defaults: defaults)
        let token = aneUnsupportedToken(for: marker, osVersion: osVersion, policyVersion: policyVersion)
        let store = defaults ?? sharedDefaults
        store.set(token, forKey: anePlanUnsupportedTokenKey)
    }

    /// True when a serialized keyboard load observed a `>= 100 MiB` ANE ledger delta for this artifact & OS.
    public static func isANERuntimeVerified(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = aneVerificationToken(for: marker, osVersion: osVersion)
        let store = defaults ?? sharedDefaults
        return store.string(forKey: aneRuntimeVerifiedTokenKey) == expected
    }

    /// Records runtime ANE ledger confirmation separately from `MLComputePlan` verification.
    public static func markANERuntimeVerified(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) {
        let token = aneVerificationToken(for: marker, osVersion: osVersion)
        let store = defaults ?? sharedDefaults
        store.set(token, forKey: aneRuntimeVerifiedTokenKey)
    }

    public static func clearANEPlanVerification(defaults: UserDefaults? = nil) {
        let store = defaults ?? sharedDefaults
        store.removeObject(forKey: anePlanVerifiedTokenKey)
        store.removeObject(forKey: aneVerifiedTokenKey)
        store.removeObject(forKey: legacyCompanionANEWarmedTokenKey)
        store.removeObject(forKey: aneRuntimeVerifiedTokenKey)
        store.removeObject(forKey: anePlanUnsupportedTokenKey)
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

    public static func isKeyboardPrefillWarmed(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        markerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let expected = keyboardWarmupToken(for: marker, osVersion: osVersion, build: build)
        let store = defaults ?? sharedDefaults
        guard store.string(forKey: keyboardPrefillWarmedTokenKey) == expected else {
            return false
        }
        let url = markerURL ?? defaultKeyboardPrefillWarmupMarkerURL
        guard let localToken = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        return localToken.trimmingCharacters(in: .whitespacesAndNewlines) == expected
    }

    /// True when every required Core ML function for the installed model (`decode`, plus `prefill`
    /// when declared in `meta.json`) is warmed in this keyboard extension sandbox.
    public static func isKeyboardFullyWarmed(
        in directory: URL = directory,
        release: Release = release,
        requiresMarker: Bool = true,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        markerURL: URL? = nil,
        prefillMarkerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) -> Bool {
        guard let installed = installed(
            in: directory,
            release: release,
            requiresMarker: requiresMarker
        ) else {
            return false
        }
        guard isKeyboardRuntimeWarmed(
            for: installed.marker,
            osVersion: osVersion,
            build: build,
            markerURL: markerURL,
            defaults: defaults
        ) else {
            return false
        }
        if metadataDeclaresPrefillChunk(at: installed.metadata) {
            return isKeyboardPrefillWarmed(
                for: installed.marker,
                osVersion: osVersion,
                build: build,
                markerURL: prefillMarkerURL,
                defaults: defaults
            )
        }
        return true
    }

    /// Shared App Group check used by the companion app to know whether the keyboard extension
    /// has already warmed every required Core ML function (`decode`, plus `prefill` when declared
    /// in `meta.json`) for the currently installed bundle, OS, and build.
    public static func isKeyboardFullWarmupRecorded(
        in directory: URL = directory,
        release: Release = release,
        requiresMarker: Bool = true,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        defaults: UserDefaults? = nil
    ) -> Bool {
        guard let installed = installed(
            in: directory,
            release: release,
            requiresMarker: requiresMarker
        ) else {
            return false
        }
        guard isKeyboardWarmupRecorded(
            for: installed.marker,
            osVersion: osVersion,
            build: build,
            defaults: defaults
        ) else {
            return false
        }
        if metadataDeclaresPrefillChunk(at: installed.metadata) {
            return isKeyboardPrefillWarmupRecorded(
                for: installed.marker,
                osVersion: osVersion,
                build: build,
                defaults: defaults
            )
        }
        return true
    }

    /// True when an automatic cloud-provider fallback (offline or PCC guardrail) may invoke Clear
    /// Cleanup without triggering a surprise cold E5RT compilation mid-dictation.
    public static func allowsKeyboardCloudFallback(
        isAppExtension: Bool = LocalCleanupRuntime.isAppExtension,
        isFullyWarmed: @autoclosure () -> Bool = isKeyboardFullyWarmed()
    ) -> Bool {
        guard isAppExtension else { return true }
        return isFullyWarmed()
    }

    /// Shared App Group check used by the companion app to know whether the keyboard extension
    /// has already finished its deferred background `prefill` compilation for this model, OS, and build.
    public static func isKeyboardPrefillWarmupRecorded(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        defaults: UserDefaults? = nil
    ) -> Bool {
        let store = defaults ?? sharedDefaults
        return store.string(forKey: keyboardPrefillWarmedTokenKey)
            == keyboardWarmupToken(for: marker, osVersion: osVersion, build: build)
    }

    public static func markKeyboardPrefillWarmed(
        for marker: String? = nil,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        markerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) {
        let token = keyboardWarmupToken(for: marker, osVersion: osVersion, build: build)
        let url = markerURL ?? defaultKeyboardPrefillWarmupMarkerURL
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try? Data(token.utf8).write(to: url, options: .atomic)
        let store = defaults ?? sharedDefaults
        store.set(token, forKey: keyboardPrefillWarmedTokenKey)
        store.removeObject(forKey: keyboardPrefillWarmupActiveAtKey)
    }

    /// Marks whether the keyboard extension is actively compiling its deferred background `prefill`
    /// function inside `ANECompilerService` so the companion app defers its own cold Clear Speech
    /// compile instead of contending on `ANECompilerService`.
    public static func setKeyboardPrefillWarmupInProgress(
        _ active: Bool,
        now: Date = Date(),
        defaults: UserDefaults? = nil
    ) {
        let store = defaults ?? sharedDefaults
        if active {
            store.set(now.timeIntervalSince1970, forKey: keyboardPrefillWarmupActiveAtKey)
        } else {
            store.removeObject(forKey: keyboardPrefillWarmupActiveAtKey)
        }
    }

    /// True when the keyboard extension recently reported an active background `prefill` compile
    /// (auto-expires after 90 s so a Jetsam kill can never permanently block companion warm-up).
    public static func isKeyboardPrefillWarmupInProgress(
        now: Date = Date(),
        defaults: UserDefaults? = nil
    ) -> Bool {
        let store = defaults ?? sharedDefaults
        let startedAt = store.double(forKey: keyboardPrefillWarmupActiveAtKey)
        guard startedAt > 0 else { return false }
        let elapsed = now.timeIntervalSince1970 - startedAt
        return elapsed >= 0 && elapsed < keyboardPrefillWarmupActiveTTL
    }

    public static func clearKeyboardRuntimeWarmup(
        markerURL: URL? = nil,
        prefillMarkerURL: URL? = nil,
        defaults: UserDefaults? = nil
    ) {
        let url = markerURL ?? defaultKeyboardWarmupMarkerURL
        try? FileManager.default.removeItem(at: url)
        if let prefillMarkerURL {
            try? FileManager.default.removeItem(at: prefillMarkerURL)
        } else if markerURL == nil {
            try? FileManager.default.removeItem(at: defaultKeyboardPrefillWarmupMarkerURL)
        }
        let store = defaults ?? sharedDefaults
        store.removeObject(forKey: keyboardWarmedTokenKey)
        store.removeObject(forKey: keyboardPrefillWarmedTokenKey)
        store.removeObject(forKey: keyboardPrefillWarmupActiveAtKey)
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
