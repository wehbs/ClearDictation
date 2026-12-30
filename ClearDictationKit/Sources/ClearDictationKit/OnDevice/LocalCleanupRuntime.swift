import Accelerate
import CoreML
import Foundation
import os

public enum LocalCleanupRuntimeError: Error, LocalizedError, Equatable {
    case modelNotInstalled
    case hardwareUnsupported
    case keyboardLoadPaused
    case lowMemoryHeadroom
    case prefillUnavailable
    case compileLeaseBusy
    case neuralEngineUnavailable
    case verificationInconclusive
    case invalidResourceSize(String)
    case invalidTokenizer(String)
    case invalidModelShape
    case nonFiniteLogits
    case missingOutput(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled:
            "Download Clear Cleanup in Clear Dictation Settings."
        case .hardwareUnsupported:
            "Clear Cleanup requires an 8 GB+ iPhone."
        case .keyboardLoadPaused:
            "Clear Cleanup paused after a memory limit — tap Retry in Settings."
        case .lowMemoryHeadroom:
            "Keyboard memory is tight for local cleanup."
        case .prefillUnavailable:
            "Clear Cleanup couldn't prepare fast prefill — try again."
        case .compileLeaseBusy:
            "Another model optimization is in progress — try again shortly."
        case .neuralEngineUnavailable:
            "Clear Cleanup requires the Neural Engine."
        case .verificationInconclusive:
            "Clear Cleanup couldn't confirm Neural Engine — try again."
        case .invalidResourceSize:
            "The Clear Cleanup model files are damaged."
        case .invalidTokenizer:
            "The Clear Cleanup tokenizer could not be loaded."
        case .invalidModelShape:
            "The Clear Cleanup model has an unexpected layout."
        case .nonFiniteLogits:
            "Clear Cleanup produced an invalid result."
        case .missingOutput:
            "Clear Cleanup did not return a result."
        }
    }
}

/// Core ML 100%-ANE runtime for Clear Dictation's fine-tuned `LFM3-1.7B` (`LUT6/INT8`)
/// English cleanup & contextual-dictionary model.
///
/// Key invariants:
/// - Runs strictly on `.cpuAndNeuralEngine` (never `.all`/GPU) so all 1.1 GB weights remain in
///   `ledger_tag_neural_nofootprint` outside the keyboard extension's Jetsam limit.
/// - Memory-maps `embed_tokens.int8` (250 MB), `embed_scales.fp16`, 4 RoPE tables, and
///   `tokenizer.bin` via `.mappedIfSafe` so resident dirty RAM stays minimal.
/// - Allocates per-call KV/conv working buffers (~12.5 MB) inside `autoreleasepool` and releases
///   them immediately when `clean(...)` returns.
/// - Contains zero network code and zero `.mlpackage` compilation calls.
///
/// Callers must serialize `clean(...)` calls on a single instance (handled by `LocalCleanupRuntimeCache`).
public final class LocalCleanupRuntime: @unchecked Sendable {
    public static let hiddenSize = 2048
    public static let vocabSize = 128_000
    public static let numAttnLayers = 11
    public static let numConvLayers = 13
    public static let numKVHeads = 4
    public static let headDim = 128
    public static let convStateWidth = 6 // k_conv (7) - 1
    public static let slidingWindow = 256
    public static let maxSeqLen = 512
    public static let numLogitChunks = 8
    public static let logitChunkSize = 16_000

    static let maxConsecutiveRepeat = 16
    static let maxNGramRepeatCount = 6
    private static let maskNegInf = Float16(-10_000.0)
    private static let fastSingleChunkTranscriptTokens = 100

    /// Output token budget for a single decode pass given the transcript length and model context.
    internal static func desiredOutputBudget(
        forTranscriptTokens transcriptTokens: Int,
        maxSeqLen: Int,
        extraSnippetTokens: Int = 0
    ) -> Int {
        let extra = max(0, extraSnippetTokens)
        let scaled = (transcriptTokens * 6) / 5 + 24 + extra
        let cap = max(160, (maxSeqLen * 45) / 100 + min(extra, maxSeqLen / 4))
        return min(cap, max(48, scaled))
    }

    /// Minimum output headroom required to approve an un-degraded single-pass long dictation
    /// without risking truncation or stripping `<dict>` / `<snippets>` / `<before>` / `<after>`.
    internal static func singlePassRequiredOutputHeadroom(
        forTranscriptTokens transcriptTokens: Int,
        extraSnippetTokens: Int = 0
    ) -> Int {
        max(48, transcriptTokens + 24 + max(0, extraSnippetTokens))
    }

    /// Computes the first KV-cache decode slot after left-padded chunked prefill.
    internal static func startSlot(
        forPromptCount count: Int,
        supportsChunkedPrefill: Bool,
        prefillChunkLen: Int
    ) -> Int {
        if supportsChunkedPrefill && count > 1 && prefillChunkLen > 1 {
            let prefixCount = count - 1
            let numChunks = (prefixCount + prefillChunkLen - 1) / prefillChunkLen
            return numChunks * prefillChunkLen + 1
        }
        return count
    }

    /// Returns `true` when the full, un-degraded prompt plus required output headroom fits
    /// cleanly inside `maxSeqLen`, allowing cross-sentence self-corrections in one pass.
    internal static func canRunSinglePass(
        startSlot: Int,
        transcriptTokens: Int,
        maxSeqLen: Int,
        extraSnippetTokens: Int = 0
    ) -> Bool {
        guard startSlot > 0, startSlot < maxSeqLen - 4 else { return false }
        let needed = singlePassRequiredOutputHeadroom(
            forTranscriptTokens: transcriptTokens,
            extraSnippetTokens: extraSnippetTokens
        )
        return startSlot + needed <= maxSeqLen
    }

    /// Sentence-boundary chunk target used when a dictation exceeds the single-pass budget.
    internal static func dynamicMaxTokensPerChunk(maxSeqLen: Int) -> Int {
        max(85, min(115, (maxSeqLen - 280) / 2))
    }

    public static var isAppExtension: Bool {
        Bundle.main.bundleURL.pathExtension == "appex"
    }

    /// Model architecture and tensor geometry parsed from `meta.json` (with legacy `LFM3-1.7B`
    /// defaults whenever keys are omitted for 100% backward compatibility with `clear-local-v3`).
    public struct ArchitectureConfig: Equatable, Sendable {
        public let modelType: String
        public let hiddenSize: Int
        public let vocabSize: Int
        public let numAttnLayers: Int
        public let numConvLayers: Int
        public let numKVHeads: Int
        public let headDim: Int
        public let kConv: Int
        public let slidingWindow: Int
        public let maxSeqLen: Int
        public let numChunks: Int
        public let chunkSizes: [Int]
        public let prefillChunkLen: Int
        public let promptContract: LocalCleanupPromptContract
        public let embedDType: LocalCleanupModelStore.EmbedDType?
        public let hasSlidingAttentionHint: Bool?

        public var convStateWidth: Int { kConv - 1 }
        public var maxLogitChunkSize: Int { chunkSizes.max() ?? LocalCleanupRuntime.logitChunkSize }
        public var includeEmptyThinkTags: Bool { modelType != "lfm2" }

        public init(
            modelType: String,
            hiddenSize: Int,
            vocabSize: Int,
            numAttnLayers: Int,
            numConvLayers: Int,
            numKVHeads: Int,
            headDim: Int,
            kConv: Int,
            slidingWindow: Int,
            maxSeqLen: Int,
            numChunks: Int,
            chunkSizes: [Int],
            prefillChunkLen: Int,
            promptContract: LocalCleanupPromptContract,
            embedDType: LocalCleanupModelStore.EmbedDType? = nil,
            hasSlidingAttentionHint: Bool? = nil
        ) {
            self.modelType = modelType
            self.hiddenSize = hiddenSize
            self.vocabSize = vocabSize
            self.numAttnLayers = numAttnLayers
            self.numConvLayers = numConvLayers
            self.numKVHeads = numKVHeads
            self.headDim = headDim
            self.kConv = kConv
            self.slidingWindow = slidingWindow
            self.maxSeqLen = maxSeqLen
            self.numChunks = numChunks
            self.chunkSizes = chunkSizes
            self.prefillChunkLen = prefillChunkLen
            self.promptContract = promptContract
            self.embedDType = embedDType
            self.hasSlidingAttentionHint = hasSlidingAttentionHint
        }

        public static let defaultLFM3 = ArchitectureConfig(
            modelType: "lfm3",
            hiddenSize: LocalCleanupRuntime.hiddenSize,
            vocabSize: LocalCleanupRuntime.vocabSize,
            numAttnLayers: LocalCleanupRuntime.numAttnLayers,
            numConvLayers: LocalCleanupRuntime.numConvLayers,
            numKVHeads: LocalCleanupRuntime.numKVHeads,
            headDim: LocalCleanupRuntime.headDim,
            kConv: LocalCleanupRuntime.convStateWidth + 1,
            slidingWindow: LocalCleanupRuntime.slidingWindow,
            maxSeqLen: LocalCleanupRuntime.maxSeqLen,
            numChunks: LocalCleanupRuntime.numLogitChunks,
            chunkSizes: Array(repeating: LocalCleanupRuntime.logitChunkSize, count: LocalCleanupRuntime.numLogitChunks),
            prefillChunkLen: 0,
            promptContract: .flat,
            embedDType: nil,
            hasSlidingAttentionHint: nil
        )

        private struct RawMetadata: Decodable {
            let modelType: String?
            let hiddenSize: Int?
            let vocabSize: Int?
            let numAttnLayers: Int?
            let numConvLayers: Int?
            let numKVHeads: Int?
            let headDim: Int?
            let kConv: Int?
            let slidingWindow: Int?
            let maxSeqLen: Int?
            let numChunks: Int?
            let chunkSizes: [Int]?
            let prefillChunkLen: Int?
            let promptContract: String?
            let embedDType: String?
            let hasSlidingAttention: Bool?

            enum CodingKeys: String, CodingKey {
                case modelType = "model_type"
                case hiddenSize = "hidden_size"
                case vocabSize = "vocab_size"
                case numAttnLayers = "num_attn_layers"
                case numConvLayers = "num_conv_layers"
                case numKVHeads = "num_kv_heads"
                case headDim = "head_dim"
                case kConv = "k_conv"
                case slidingWindow = "sliding_window"
                case maxSeqLen = "max_seq_len"
                case numChunks = "num_chunks"
                case chunkSizes = "chunk_sizes"
                case prefillChunkLen = "prefill_chunk_len"
                case promptContract = "prompt_contract"
                case embedDType = "embed_dtype"
                case hasSlidingAttention = "has_sliding_attention"
            }
        }

        public static func parse(from data: Data) throws -> ArchitectureConfig {
            let raw: RawMetadata
            do {
                raw = try JSONDecoder().decode(RawMetadata.self, from: data)
            } catch {
                throw LocalCleanupRuntimeError.invalidModelShape
            }

            let modelType = raw.modelType ?? "lfm3"
            let hiddenSize = raw.hiddenSize ?? LocalCleanupRuntime.hiddenSize
            let vocabSize = raw.vocabSize ?? LocalCleanupRuntime.vocabSize
            let numAttnLayers = raw.numAttnLayers ?? LocalCleanupRuntime.numAttnLayers
            let numConvLayers = raw.numConvLayers ?? LocalCleanupRuntime.numConvLayers
            let numKVHeads = raw.numKVHeads ?? LocalCleanupRuntime.numKVHeads
            let headDim = raw.headDim ?? LocalCleanupRuntime.headDim
            let kConv = raw.kConv ?? (LocalCleanupRuntime.convStateWidth + 1)
            let slidingWindow = raw.slidingWindow ?? LocalCleanupRuntime.slidingWindow
            let maxSeqLen = raw.maxSeqLen ?? LocalCleanupRuntime.maxSeqLen
            let prefillChunkLen = (raw.prefillChunkLen ?? 0) > 1 ? (raw.prefillChunkLen ?? 0) : 0
            let promptContract = LocalCleanupPromptContract.resolved(from: raw.promptContract)

            let embedDType: LocalCleanupModelStore.EmbedDType?
            if let rawEmbedDType = raw.embedDType {
                guard let parsed = LocalCleanupModelStore.EmbedDType(rawValue: rawEmbedDType) else {
                    throw LocalCleanupRuntimeError.invalidModelShape
                }
                embedDType = parsed
            } else {
                embedDType = nil
            }

            let resolvedChunkSizes: [Int]
            let resolvedNumChunks: Int
            if let explicitSizes = raw.chunkSizes, !explicitSizes.isEmpty {
                resolvedChunkSizes = explicitSizes
                resolvedNumChunks = raw.numChunks ?? explicitSizes.count
            } else if let explicitNumChunks = raw.numChunks {
                guard explicitNumChunks > 0, vocabSize > 0, vocabSize % explicitNumChunks == 0 else {
                    throw LocalCleanupRuntimeError.invalidModelShape
                }
                resolvedNumChunks = explicitNumChunks
                resolvedChunkSizes = Array(repeating: vocabSize / explicitNumChunks, count: explicitNumChunks)
            } else if vocabSize == LocalCleanupRuntime.vocabSize {
                resolvedNumChunks = LocalCleanupRuntime.numLogitChunks
                resolvedChunkSizes = Array(repeating: LocalCleanupRuntime.logitChunkSize, count: LocalCleanupRuntime.numLogitChunks)
            } else {
                resolvedNumChunks = 1
                resolvedChunkSizes = [vocabSize]
            }

            guard hiddenSize > 0,
                  vocabSize > 0,
                  numAttnLayers > 0,
                  numConvLayers > 0,
                  numKVHeads > 0,
                  headDim > 0,
                  kConv >= 2,
                  slidingWindow > 0,
                  maxSeqLen > 0,
                  resolvedNumChunks > 0,
                  resolvedChunkSizes.count == resolvedNumChunks,
                  resolvedChunkSizes.allSatisfy({ $0 > 0 }),
                  resolvedChunkSizes.reduce(0, +) == vocabSize else {
                throw LocalCleanupRuntimeError.invalidModelShape
            }

            return ArchitectureConfig(
                modelType: modelType,
                hiddenSize: hiddenSize,
                vocabSize: vocabSize,
                numAttnLayers: numAttnLayers,
                numConvLayers: numConvLayers,
                numKVHeads: numKVHeads,
                headDim: headDim,
                kConv: kConv,
                slidingWindow: slidingWindow,
                maxSeqLen: maxSeqLen,
                numChunks: resolvedNumChunks,
                chunkSizes: resolvedChunkSizes,
                prefillChunkLen: prefillChunkLen,
                promptContract: promptContract,
                embedDType: embedDType,
                hasSlidingAttentionHint: raw.hasSlidingAttention
            )
        }

        public static func load(from url: URL) throws -> ArchitectureConfig {
            let data = try Data(contentsOf: url)
            return try parse(from: data)
        }
    }

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "LocalCleanup")

    internal struct InferenceTelemetry: Equatable, Sendable {
        var usedChunkedPrefill: Bool?
        var prefillMs: Int
        var decodeMs: Int
        var promptTokens: Int
        var outputTokens: Int
        var chunkCount: Int
    }

    private struct PrefillState: @unchecked Sendable {
        var model: MLModel?
        var chunkLen: Int

        var supportsChunkedPrefill: Bool {
            model != nil && chunkLen > 1
        }
    }

    private final class UncheckedModelBox: @unchecked Sendable {
        let model: MLModel

        init(_ model: MLModel) {
            self.model = model
        }
    }

    private let decodeModel: MLModel
    private let prefillState: OSAllocatedUnfairLock<PrefillState>
    public let architecture: ArchitectureConfig
    public var modelType: String { architecture.modelType }
    public let embedDType: LocalCleanupModelStore.EmbedDType
    public let hasSlidingAttention: Bool
    public var prefillChunkLen: Int {
        prefillState.withLock { $0.chunkLen }
    }
    public let promptContract: LocalCleanupPromptContract
    private let embedTokensData: Data
    private let embedScalesData: Data
    private let ropeCosFullData: Data
    private let ropeSinFullData: Data
    private let ropeCosSlidingData: Data?
    private let ropeSinSlidingData: Data?
    private let tokenizer: LocalCleanupTokenizer
    private let eosTokenIDs: Set<Int>

    public var supportsChunkedPrefill: Bool {
        prefillState.withLock { $0.supportsChunkedPrefill }
    }

    internal static func loadPrefillModel(at modelURL: URL) -> MLModel? {
        let prefillConfig = MLModelConfiguration()
        // Never `.all`: GPU weight copies spike dirty memory inside the keyboard extension.
        prefillConfig.computeUnits = .cpuAndNeuralEngine
        prefillConfig.functionName = "prefill"
        return autoreleasepool {
            do {
                return try MLModel(contentsOf: modelURL, configuration: prefillConfig)
            } catch {
                let detail = NeuralEngineComputePlanInspector.formatLoadError(error)
                logger.error("clear-local: prefill MLModel load failed: \(detail, privacy: .public)")
                return nil
            }
        }
    }

    /// Resolves and validates the `prefill` model, retrying sequentially once ONLY when loading
    /// returned `nil` (transient contention with parallel `decode` or `ANECompilerService` XPC
    /// hiccup). Deterministic shape validation failures return `nil` immediately without retrying.
    internal static func resolvePrefillCandidate<Model>(
        parallelCandidate: Model?,
        usedParallelLoad: Bool,
        isCancelled: () -> Bool,
        loadSequentially: () -> Model?,
        validate: (Model) -> Bool
    ) -> Model? {
        if usedParallelLoad {
            if let parallelCandidate {
                return validate(parallelCandidate) ? parallelCandidate : nil
            }
            guard !isCancelled() else { return nil }
            logger.notice("clear-local: parallel prefill load missed; retrying sequentially after decode")
            if let retryCandidate = loadSequentially() {
                return validate(retryCandidate) ? retryCandidate : nil
            }
            return nil
        }

        if let first = loadSequentially() {
            return validate(first) ? first : nil
        }
        guard !isCancelled() else { return nil }
        logger.notice("clear-local: sequential prefill load missed; retrying once")
        if let retry = loadSequentially() {
            return validate(retry) ? retry : nil
        }
        return nil
    }

    internal static func validatePrefillModel(
        _ candidate: MLModel,
        declaredPrefillChunk: Int,
        architecture: ArchitectureConfig,
        hasSlidingAttention: Bool
    ) -> Bool {
        guard declaredPrefillChunk > 1,
              matchesShape(candidate, input: "hidden_states", expected: [1, declaredPrefillChunk, architecture.hiddenSize]),
              matchesShape(candidate, input: "k_cache", expected: [architecture.numAttnLayers, architecture.numKVHeads, architecture.maxSeqLen, architecture.headDim]),
              matchesShape(candidate, input: "conv_states", expected: [architecture.numConvLayers, architecture.hiddenSize, architecture.convStateWidth]),
              matchesShape(candidate, input: "attn_bias_full", expected: [1, 1, declaredPrefillChunk, architecture.maxSeqLen + declaredPrefillChunk]),
              matchesShape(candidate, input: "rope_cos_full", expected: [1, 1, declaredPrefillChunk, architecture.headDim]) else {
            return false
        }
        if hasSlidingAttention {
            return matchesShape(
                candidate,
                input: "attn_bias_sliding",
                expected: [1, 1, declaredPrefillChunk, architecture.maxSeqLen + declaredPrefillChunk]
            )
        }
        return candidate.modelDescription.inputDescriptionsByName["attn_bias_sliding"] == nil
    }

    @discardableResult
    internal func attachPrefillModel(_ candidate: MLModel) -> Bool {
        let declaredPrefillChunk = architecture.prefillChunkLen
        guard Self.validatePrefillModel(
            candidate,
            declaredPrefillChunk: declaredPrefillChunk,
            architecture: architecture,
            hasSlidingAttention: hasSlidingAttention
        ) else {
            return false
        }
        let box = UncheckedModelBox(candidate)
        return prefillState.withLock { state in
            if state.model != nil {
                return true
            }
            state.model = box.model
            state.chunkLen = declaredPrefillChunk
            return true
        }
    }

    /// Convenience initializer for loading directly from a local export or installed model directory
    /// (used by macOS CLI benchmarks and local dev runs).
    public convenience init(
        localDirectory: URL,
        requiresMarker: Bool = false,
        requireBinaryCache: Bool = LocalCleanupRuntime.isAppExtension,
        loadPrefill: Bool = true,
        parallelMultiFunctionLoad: Bool = false
    ) throws {
        guard let installed = LocalCleanupModelStore.installed(
            in: localDirectory,
            requiresMarker: requiresMarker
        ) else {
            throw LocalCleanupRuntimeError.modelNotInstalled
        }
        try self.init(
            installed: installed,
            requireBinaryCache: requireBinaryCache,
            loadPrefill: loadPrefill,
            parallelMultiFunctionLoad: parallelMultiFunctionLoad
        )
    }

    public init(
        installed: LocalCleanupModelStore.Installed,
        requireBinaryCache: Bool = LocalCleanupRuntime.isAppExtension,
        loadPrefill: Bool = true,
        parallelMultiFunctionLoad: Bool = false
    ) throws {
        try Task.checkCancellation()
        let parsedArchitecture: ArchitectureConfig
        if let metaData = try? Data(contentsOf: installed.metadata) {
            parsedArchitecture = try ArchitectureConfig.parse(from: metaData)
        } else {
            parsedArchitecture = .defaultLFM3
        }
        architecture = parsedArchitecture
        promptContract = parsedArchitecture.promptContract

        if let declaredEmbedDType = parsedArchitecture.embedDType, declaredEmbedDType != installed.embedDType {
            throw LocalCleanupRuntimeError.invalidModelShape
        }
        embedDType = installed.embedDType

        let expectedEmbedBytes: Int
        switch embedDType {
        case .int8:
            expectedEmbedBytes = parsedArchitecture.vocabSize * parsedArchitecture.hiddenSize
        case .int4:
            guard parsedArchitecture.hiddenSize % 2 == 0 else {
                throw LocalCleanupRuntimeError.invalidModelShape
            }
            expectedEmbedBytes = parsedArchitecture.vocabSize * (parsedArchitecture.hiddenSize / 2)
        }
        embedTokensData = try Self.mapFile(
            installed.embedTokens,
            expectedBytes: expectedEmbedBytes
        )
        embedScalesData = try Self.mapFile(
            installed.embedScales,
            expectedBytes: parsedArchitecture.vocabSize * MemoryLayout<Float16>.size
        )
        let ropeExpectedBytes = parsedArchitecture.maxSeqLen * parsedArchitecture.headDim * MemoryLayout<Float16>.size
        ropeCosFullData = try Self.mapFile(installed.ropeCosFull, expectedBytes: ropeExpectedBytes)
        ropeSinFullData = try Self.mapFile(installed.ropeSinFull, expectedBytes: ropeExpectedBytes)

        do {
            tokenizer = try LocalCleanupTokenizer(
                jsonURL: installed.tokenizer,
                cacheURL: installed.tokenizerCache,
                requireBinaryCache: requireBinaryCache
            )
        } catch {
            throw LocalCleanupRuntimeError.invalidTokenizer(error.localizedDescription)
        }
        eosTokenIDs = [Int(tokenizer.imEndTokenID), Int(tokenizer.endOfTextTokenID)]

        let declaredPrefillChunk = parsedArchitecture.prefillChunkLen
        let shouldAttemptPrefill = loadPrefill && declaredPrefillChunk > 1

        try Task.checkCancellation()
        let prefillCandidateBox = OSAllocatedUnfairLock<UncheckedModelBox?>(initialState: nil)
        let parallelGroup: DispatchGroup?
        if shouldAttemptPrefill && parallelMultiFunctionLoad {
            // Warm multi-function reload: load `decode` and `prefill` concurrently on separate
            // `.cpuAndNeuralEngine` configurations (~1.8x faster than sequential on iPhone Duo).
            let group = DispatchGroup()
            let modelURL = installed.model
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                if let candidate = Self.loadPrefillModel(at: modelURL) {
                    let box = UncheckedModelBox(candidate)
                    prefillCandidateBox.withLock { $0 = box }
                }
                group.leave()
            }
            parallelGroup = group
        } else {
            parallelGroup = nil
        }
        // Always drain any concurrent prefill load before throwing or returning so no detached
        // Core ML load retains memory past `init`.
        defer {
            parallelGroup?.wait()
        }

        let loadedDecode: MLModel = try autoreleasepool {
            let decodeConfig = MLModelConfiguration()
            // Never `.all`: GPU weight copies spike dirty memory inside the keyboard extension.
            decodeConfig.computeUnits = .cpuAndNeuralEngine
            if declaredPrefillChunk > 1 {
                decodeConfig.functionName = "decode"
                if let multiFuncDecode = try? MLModel(contentsOf: installed.model, configuration: decodeConfig) {
                    return multiFuncDecode
                }
                decodeConfig.functionName = nil
                return try MLModel(contentsOf: installed.model, configuration: decodeConfig)
            } else {
                return try MLModel(contentsOf: installed.model, configuration: decodeConfig)
            }
        }
        decodeModel = loadedDecode

        guard Self.matchesShape(decodeModel, input: "hidden_states", expected: [1, 1, parsedArchitecture.hiddenSize]),
              Self.matchesShape(decodeModel, input: "k_cache", expected: [parsedArchitecture.numAttnLayers, parsedArchitecture.numKVHeads, parsedArchitecture.maxSeqLen, parsedArchitecture.headDim]),
              Self.matchesShape(decodeModel, input: "conv_states", expected: [parsedArchitecture.numConvLayers, parsedArchitecture.hiddenSize, parsedArchitecture.convStateWidth]) else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }

        let slidingPresent = decodeModel.modelDescription.inputDescriptionsByName["attn_bias_sliding"] != nil
        hasSlidingAttention = slidingPresent
        if slidingPresent {
            guard let cosSlidingURL = installed.ropeCosSliding,
                  let sinSlidingURL = installed.ropeSinSliding else {
                throw LocalCleanupRuntimeError.invalidResourceSize("missing sliding RoPE tables")
            }
            ropeCosSlidingData = try Self.mapFile(cosSlidingURL, expectedBytes: ropeExpectedBytes)
            ropeSinSlidingData = try Self.mapFile(sinSlidingURL, expectedBytes: ropeExpectedBytes)
        } else {
            ropeCosSlidingData = nil
            ropeSinSlidingData = nil
        }

        var loadedPrefill: MLModel?
        var resolvedPrefillChunk = 0
        if shouldAttemptPrefill {
            let parallelCandidate: MLModel?
            if let parallelGroup {
                parallelGroup.wait()
                try Task.checkCancellation()
                let resolvedBox: UncheckedModelBox? = prefillCandidateBox.withLock { box in
                    let resolved = box
                    box = nil
                    return resolved
                }
                parallelCandidate = resolvedBox?.model
            } else {
                try Task.checkCancellation()
                parallelCandidate = nil
            }
            if let candidate = Self.resolvePrefillCandidate(
                parallelCandidate: parallelCandidate,
                usedParallelLoad: parallelGroup != nil,
                isCancelled: { Task.isCancelled },
                loadSequentially: { Self.loadPrefillModel(at: installed.model) },
                validate: { candidate in
                    Self.validatePrefillModel(
                        candidate,
                        declaredPrefillChunk: declaredPrefillChunk,
                        architecture: parsedArchitecture,
                        hasSlidingAttention: slidingPresent
                    )
                }
            ) {
                loadedPrefill = candidate
                resolvedPrefillChunk = declaredPrefillChunk
            }
        }
        prefillState = OSAllocatedUnfairLock(
            initialState: PrefillState(model: loadedPrefill, chunkLen: resolvedPrefillChunk)
        )
    }

    /// Cleans a dictated English transcript using the local 100%-ANE model, applying contextual
    /// dictionary entries, snippets, styles, custom instructions, and read-only cursor context.
    public func clean(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) throws -> String {
        try cleanWithTelemetry(
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            onPartialText: onPartialText
        ).text
    }

    internal func cleanWithTelemetry(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) throws -> (text: String, telemetry: InferenceTelemetry) {
        let trimmedRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else {
            return (
                "",
                InferenceTelemetry(
                    usedChunkedPrefill: nil,
                    prefillMs: 0,
                    decodeMs: 0,
                    promptTokens: 0,
                    outputTokens: 0,
                    chunkCount: 0
                )
            )
        }

        // Snapshot prefill state once so prompt slot sizing and autoregressive decode stay
        // consistent if background `prefill` compilation attaches mid-call.
        let prefillSnapshot = prefillState.withLock { $0 }

        let rawTokenCount = tokenizer.encode(trimmedRaw).count
        let extraSnippetTokens = estimatedExtraSnippetTokens(for: trimmedRaw, snippets: config.effectiveSnippets)
        if rawTokenCount <= Self.fastSingleChunkTranscriptTokens {
            return try cleanSingleChunk(
                rawTranscript: trimmedRaw,
                config: config,
                cursorContext: cursorContext,
                extraSnippetTokens: extraSnippetTokens,
                prefill: prefillSnapshot,
                onPartialText: onPartialText
            )
        }

        // Dynamic single-pass check: keep 100-165+ token dictations in ONE pass whenever the full,
        // un-degraded prompt (all `<dict>`, `<snippets>`, `<before>`/`<after>`, `<custom>`) plus
        // safe output headroom fits inside `architecture.maxSeqLen`. Preserves cross-sentence
        // self-corrections ("scratch Tuesday...") without stripping `<dict>`.
        let fullPrompt = buildPromptAttempt(
            rawTranscript: trimmedRaw,
            config: config,
            cursorContext: cursorContext,
            dictCap: LocalCleanupPromptBuilder.defaultMaxDictEntries,
            snipCap: LocalCleanupPromptBuilder.defaultMaxSnippets,
            includeCursor: true,
            onlyDifferingDict: false,
            includeCustomInstructions: true,
            includeFormattingInstructions: true
        )
        let fullSlot = startSlot(forPromptCount: fullPrompt.ids.count, prefill: prefillSnapshot)
        if Self.canRunSinglePass(
            startSlot: fullSlot,
            transcriptTokens: rawTokenCount,
            maxSeqLen: architecture.maxSeqLen,
            extraSnippetTokens: extraSnippetTokens
        ) {
            return try cleanSingleChunk(
                rawTranscript: trimmedRaw,
                config: config,
                cursorContext: cursorContext,
                extraSnippetTokens: extraSnippetTokens,
                prebuiltPrompt: fullPrompt,
                prefill: prefillSnapshot,
                onPartialText: onPartialText
            )
        }

        // Genuinely long dictation exceeding single-pass capacity: split cleanly at sentence
        // boundaries so each window keeps its full contextual dictionary inside `maxSeqLen`.
        let maxTokensPerChunk = Self.dynamicMaxTokensPerChunk(maxSeqLen: architecture.maxSeqLen)
        let chunks = Self.splitLongTranscript(
            trimmedRaw,
            tokenizer: tokenizer,
            maxTokensPerChunk: maxTokensPerChunk
        )
        var cleanedParts: [String] = []
        cleanedParts.reserveCapacity(chunks.count)
        var aggregated = InferenceTelemetry(
            usedChunkedPrefill: nil,
            prefillMs: 0,
            decodeMs: 0,
            promptTokens: 0,
            outputTokens: 0,
            chunkCount: chunks.count
        )
        for (idx, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let chunkCursor: CursorContext?
            if idx == 0 {
                chunkCursor = cursorContext.flatMap { CursorContext(beforeCursor: $0.beforeCursor, afterCursor: nil) }
            } else if idx == chunks.count - 1 {
                chunkCursor = cursorContext.flatMap { CursorContext(beforeCursor: nil, afterCursor: $0.afterCursor) }
            } else {
                chunkCursor = nil
            }
            let prefix = cleanedParts.isEmpty ? "" : cleanedParts.joined(separator: " ") + " "
            let chunkPartial: (@Sendable (String) -> Void)?
            if let onPartialText {
                chunkPartial = { partial in
                    onPartialText(prefix + partial)
                }
            } else {
                chunkPartial = nil
            }
            let chunkSnippetExtra = estimatedExtraSnippetTokens(for: chunk, snippets: config.effectiveSnippets)
            let partResult = try cleanSingleChunk(
                rawTranscript: chunk,
                config: config,
                cursorContext: chunkCursor,
                extraSnippetTokens: chunkSnippetExtra,
                prefill: prefillSnapshot,
                onPartialText: chunkPartial
            )
            if let chunkUsedPrefill = partResult.telemetry.usedChunkedPrefill {
                aggregated.usedChunkedPrefill = (aggregated.usedChunkedPrefill ?? true) && chunkUsedPrefill
            }
            aggregated.prefillMs += partResult.telemetry.prefillMs
            aggregated.decodeMs += partResult.telemetry.decodeMs
            aggregated.promptTokens += partResult.telemetry.promptTokens
            aggregated.outputTokens += partResult.telemetry.outputTokens
            if !partResult.text.isEmpty {
                cleanedParts.append(partResult.text)
            }
        }
        return (cleanedParts.joined(separator: " "), aggregated)
    }

    private func startSlot(forPromptCount count: Int, prefill: PrefillState) -> Int {
        Self.startSlot(
            forPromptCount: count,
            supportsChunkedPrefill: prefill.supportsChunkedPrefill,
            prefillChunkLen: prefill.chunkLen
        )
    }

    private func estimatedExtraSnippetTokens(
        for transcript: String,
        snippets: [String: String]
    ) -> Int {
        guard !snippets.isEmpty else { return 0 }
        var extra = 0
        for (rawTrigger, expansion) in snippets {
            let trig = rawTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trig.isEmpty else { continue }
            let matchCount = LocalCleanupPromptBuilder.matchingSnippetRanges(trigger: trig, in: transcript).count
            guard matchCount > 0 else { continue }
            let diff = tokenizer.encode(expansion).count - tokenizer.encode(trig).count
            if diff > 0 {
                extra += diff * matchCount
            }
        }
        return min(extra, max(64, architecture.maxSeqLen / 2))
    }

    private func cleanSingleChunk(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext?,
        extraSnippetTokens: Int = 0,
        prebuiltPrompt: (ids: [Int32], candidates: [LocalCleanupSpanRetriever.Candidate])? = nil,
        prefill: PrefillState,
        onPartialText: (@Sendable (String) -> Void)?
    ) throws -> (text: String, telemetry: InferenceTelemetry) {
        let transcriptTokens = tokenizer.encode(rawTranscript).count
        let desiredOutputBudget = Self.desiredOutputBudget(
            forTranscriptTokens: transcriptTokens,
            maxSeqLen: architecture.maxSeqLen,
            extraSnippetTokens: extraSnippetTokens
        )
        let (promptIDs, retrievedCandidates) = prebuiltPrompt ?? buildFittingPromptIDs(
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            desiredOutputBudget: desiredOutputBudget,
            prefill: prefill
        )
        let startSlot = self.startSlot(forPromptCount: promptIDs.count, prefill: prefill)
        guard !promptIDs.isEmpty, startSlot < architecture.maxSeqLen - 4 else {
            return (
                rawTranscript,
                InferenceTelemetry(
                    usedChunkedPrefill: nil,
                    prefillMs: 0,
                    decodeMs: 0,
                    promptTokens: promptIDs.count,
                    outputTokens: 0,
                    chunkCount: 1
                )
            )
        }

        let maxNewTokens = min(architecture.maxSeqLen - startSlot, desiredOutputBudget)
        let styledPartialText: (@Sendable (String) -> Void)? = onPartialText.map { callback in
            let forceLowercase = config.style == .veryCasual
            return { partial in
                callback(forceLowercase ? partial.lowercased() : partial)
            }
        }
        let decodeOutput = try autoreleasepool {
            try runAutoregressiveDecode(
                promptIDs: promptIDs,
                maxNewTokens: maxNewTokens,
                rawTranscriptLower: rawTranscript.lowercased(),
                prefill: prefill,
                onPartialText: styledPartialText
            )
        }
        let generatedText = decodeOutput.text

        let spellSnapped: String
        if promptContract == .spanDirect && !retrievedCandidates.isEmpty {
            spellSnapped = LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: generatedText,
                rawTranscript: rawTranscript,
                candidates: retrievedCandidates
            )
        } else {
            spellSnapped = generatedText
        }

        let effectiveSnippets = config.effectiveSnippets
        let postProcessed: String
        if !effectiveSnippets.isEmpty {
            postProcessed = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
                in: spellSnapped,
                snippets: effectiveSnippets,
                rawTranscript: rawTranscript,
                protectedTerms: Set(retrievedCandidates.map(\.term))
            )
        } else {
            postProcessed = spellSnapped
        }

        let normalized = Self.normalizeOutput(
            postProcessed,
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            retrievedTerms: retrievedCandidates.map(\.term)
        )
        return (normalized, decodeOutput.telemetry)
    }

    private func buildPromptAttempt(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext?,
        dictCap: Int,
        snipCap: Int,
        includeCursor: Bool,
        onlyDifferingDict: Bool,
        includeCustomInstructions: Bool,
        includeFormattingInstructions: Bool
    ) -> (ids: [Int32], candidates: [LocalCleanupSpanRetriever.Candidate]) {
        let candidates: [LocalCleanupSpanRetriever.Candidate]
        if promptContract == .spanDirect && dictCap > 0 {
            let rawCands = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: config.effectiveVocabulary,
                transcript: rawTranscript,
                maxTotal: min(dictCap, 12)
            )
            if onlyDifferingDict {
                // Preserve candidates where the spoken text actually differs from the target
                // spelling (e.g. "Fuses" => Fusus) before dropping exact already-spelled terms.
                let diff = rawCands.filter { $0.span != $0.term }
                candidates = diff.isEmpty ? rawCands : diff
            } else {
                candidates = rawCands
            }
        } else {
            candidates = []
        }
        var attemptConfig = config
        if !includeCustomInstructions {
            attemptConfig.customInstructions = ""
            attemptConfig.customInstructionsEnabled = false
        }
        if !includeFormattingInstructions {
            attemptConfig.numbersAsDigits = false
            attemptConfig.useBulletPoints = false
        }
        let prompt = LocalCleanupPromptBuilder.renderChatPrompt(
            transcript: rawTranscript,
            config: attemptConfig,
            cursorContext: includeCursor ? cursorContext : nil,
            filterDictionary: true,
            maxDictEntries: dictCap,
            maxSnippets: snipCap,
            contract: promptContract,
            precomputedCandidates: promptContract == .spanDirect ? candidates : nil,
            includeEmptyThinkTags: architecture.includeEmptyThinkTags
        )
        let ids = tokenizer.encode(prompt)
        return (ids, candidates)
    }

    private func buildFittingPromptIDs(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext?,
        desiredOutputBudget: Int,
        prefill: PrefillState
    ) -> (ids: [Int32], candidates: [LocalCleanupSpanRetriever.Candidate]) {
        let attempts: [(dictCap: Int, snipCap: Int, includeCursor: Bool, onlyDifferingDict: Bool, includeCustomInstructions: Bool, includeFormattingInstructions: Bool)] = [
            (LocalCleanupPromptBuilder.defaultMaxDictEntries, LocalCleanupPromptBuilder.defaultMaxSnippets, true, false, true, true),
            (LocalCleanupPromptBuilder.defaultMaxDictEntries, LocalCleanupPromptBuilder.defaultMaxSnippets, true, true, true, true),
            (8, 6, true, true, true, true),
            (4, 4, false, true, true, true),
            (0, 0, false, true, true, true),
            (0, 0, false, true, false, true),
            (0, 0, false, true, false, false),
        ]
        var lastIDs: [Int32] = []
        var lastCandidates: [LocalCleanupSpanRetriever.Candidate] = []
        for attempt in attempts {
            let (ids, candidates) = buildPromptAttempt(
                rawTranscript: rawTranscript,
                config: config,
                cursorContext: cursorContext,
                dictCap: attempt.dictCap,
                snipCap: attempt.snipCap,
                includeCursor: attempt.includeCursor,
                onlyDifferingDict: attempt.onlyDifferingDict,
                includeCustomInstructions: attempt.includeCustomInstructions,
                includeFormattingInstructions: attempt.includeFormattingInstructions
            )
            lastIDs = ids
            lastCandidates = candidates
            let slot = self.startSlot(forPromptCount: ids.count, prefill: prefill)
            if slot + desiredOutputBudget <= architecture.maxSeqLen {
                return (ids, candidates)
            }
        }
        // Never slice off `<|startoftext|><|im_start|>system` from the front of the prompt: if
        // even the minimal framing exceeds `maxSeqLen`, let `cleanSingleChunk` fall back cleanly
        // to returning `rawTranscript`.
        let finalSlot = self.startSlot(forPromptCount: lastIDs.count, prefill: prefill)
        guard finalSlot < architecture.maxSeqLen - 16 else {
            return ([], lastCandidates)
        }
        return (lastIDs, lastCandidates)
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: ContinuousClock.now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds) / 1e18
        return max(0, Int(((seconds + attoseconds) * 1000).rounded()))
    }

    private func runAutoregressiveDecode(
        promptIDs: [Int32],
        maxNewTokens: Int,
        rawTranscriptLower: String = "",
        prefill: PrefillState,
        onPartialText: (@Sendable (String) -> Void)?
    ) throws -> (text: String, telemetry: InferenceTelemetry) {
        let arch = architecture
        let kvCount = arch.numAttnLayers * arch.numKVHeads * arch.maxSeqLen * arch.headDim
        let kCache = try MLMultiArray(
            shape: [
                NSNumber(value: arch.numAttnLayers),
                NSNumber(value: arch.numKVHeads),
                NSNumber(value: arch.maxSeqLen),
                NSNumber(value: arch.headDim),
            ],
            dataType: .float16
        )
        let vCache = try MLMultiArray(
            shape: [
                NSNumber(value: arch.numAttnLayers),
                NSNumber(value: arch.numKVHeads),
                NSNumber(value: arch.maxSeqLen),
                NSNumber(value: arch.headDim),
            ],
            dataType: .float16
        )
        let kPtr = kCache.dataPointer.bindMemory(to: Float16.self, capacity: kvCount)
        let vPtr = vCache.dataPointer.bindMemory(to: Float16.self, capacity: kvCount)
        memset(kPtr, 0, kvCount * MemoryLayout<Float16>.size)
        memset(vPtr, 0, kvCount * MemoryLayout<Float16>.size)

        let convCount = arch.numConvLayers * arch.hiddenSize * arch.convStateWidth
        let convStates = try MLMultiArray(
            shape: [
                NSNumber(value: arch.numConvLayers),
                NSNumber(value: arch.hiddenSize),
                NSNumber(value: arch.convStateWidth),
            ],
            dataType: .float16
        )
        let convPtr = convStates.dataPointer.bindMemory(to: Float16.self, capacity: convCount)
        memset(convPtr, 0, convCount * MemoryLayout<Float16>.size)

        let hiddenStates = try MLMultiArray(shape: [1, 1, NSNumber(value: arch.hiddenSize)], dataType: .float16)
        let ropeCosFull = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: arch.headDim)], dataType: .float16)
        let ropeSinFull = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: arch.headDim)], dataType: .float16)
        let attnBiasFull = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: arch.maxSeqLen + 1)], dataType: .float16)

        let hiddenPtr = hiddenStates.dataPointer.bindMemory(to: Float16.self, capacity: arch.hiddenSize)
        let cosFPtr = ropeCosFull.dataPointer.bindMemory(to: Float16.self, capacity: arch.headDim)
        let sinFPtr = ropeSinFull.dataPointer.bindMemory(to: Float16.self, capacity: arch.headDim)
        let biasFPtr = attnBiasFull.dataPointer.bindMemory(to: Float16.self, capacity: arch.maxSeqLen + 1)

        for i in 0..<arch.maxSeqLen {
            biasFPtr[i] = Self.maskNegInf
        }
        biasFPtr[arch.maxSeqLen] = Float16(0.0)

        var decodeFeatures: [String: Any] = [
            "hidden_states": MLFeatureValue(multiArray: hiddenStates),
            "rope_cos_full": MLFeatureValue(multiArray: ropeCosFull),
            "rope_sin_full": MLFeatureValue(multiArray: ropeSinFull),
            "attn_bias_full": MLFeatureValue(multiArray: attnBiasFull),
            "k_cache": MLFeatureValue(multiArray: kCache),
            "v_cache": MLFeatureValue(multiArray: vCache),
            "conv_states": MLFeatureValue(multiArray: convStates),
        ]

        var cosSPtr: UnsafeMutablePointer<Float16>?
        var sinSPtr: UnsafeMutablePointer<Float16>?
        var biasSPtr: UnsafeMutablePointer<Float16>?
        if hasSlidingAttention {
            let ropeCosSliding = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: arch.headDim)], dataType: .float16)
            let ropeSinSliding = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: arch.headDim)], dataType: .float16)
            let attnBiasSliding = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: arch.maxSeqLen + 1)], dataType: .float16)
            let cPtr = ropeCosSliding.dataPointer.bindMemory(to: Float16.self, capacity: arch.headDim)
            let sPtr = ropeSinSliding.dataPointer.bindMemory(to: Float16.self, capacity: arch.headDim)
            let bPtr = attnBiasSliding.dataPointer.bindMemory(to: Float16.self, capacity: arch.maxSeqLen + 1)
            for i in 0..<arch.maxSeqLen {
                bPtr[i] = Self.maskNegInf
            }
            bPtr[arch.maxSeqLen] = Float16(0.0)
            cosSPtr = cPtr
            sinSPtr = sPtr
            biasSPtr = bPtr
            decodeFeatures["rope_cos_sliding"] = MLFeatureValue(multiArray: ropeCosSliding)
            decodeFeatures["rope_sin_sliding"] = MLFeatureValue(multiArray: ropeSinSliding)
            decodeFeatures["attn_bias_sliding"] = MLFeatureValue(multiArray: attnBiasSliding)
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: decodeFeatures)

        var embedScratch = [Float](repeating: 0, count: arch.hiddenSize)
        var chunkLogitsScratch = [Float](repeating: 0, count: arch.maxLogitChunkSize)
        var predictionOptions: MLPredictionOptions? = makeDecodePredictionOptions()

        func runDecodeStep(
            tokenID: Int,
            slot: Int,
            rpos: Int,
            pad: Int,
            computeNextToken: Bool,
            unmaskPrev: Bool = true
        ) throws -> Int {
            try Task.checkCancellation()
            guard tokenID >= 0 && tokenID < arch.vocabSize else {
                throw LocalCleanupRuntimeError.nonFiniteLogits
            }
            return try autoreleasepool {
                fillTokenEmbedding(tokenID: tokenID, into: hiddenPtr, scratch: &embedScratch)
                let ropeByteOffset = rpos * arch.headDim * MemoryLayout<Float16>.size
                let ropeBytes = arch.headDim * MemoryLayout<Float16>.size
                _ = ropeCosFullData.withUnsafeBytes { raw in
                    memcpy(cosFPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                }
                _ = ropeSinFullData.withUnsafeBytes { raw in
                    memcpy(sinFPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                }
                if let cosSPtr, let sinSPtr, let ropeCosSlidingData, let ropeSinSlidingData {
                    _ = ropeCosSlidingData.withUnsafeBytes { raw in
                        memcpy(cosSPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                    }
                    _ = ropeSinSlidingData.withUnsafeBytes { raw in
                        memcpy(sinSPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                    }
                }

                if unmaskPrev && slot > pad {
                    biasFPtr[slot - 1] = Float16(0.0)
                    if let biasSPtr {
                        biasSPtr[slot - 1] = Float16(0.0)
                        let evict = slot - arch.slidingWindow
                        if evict >= pad {
                            biasSPtr[evict] = Self.maskNegInf
                        }
                    }
                }

                let output: any MLFeatureProvider
                if let options = predictionOptions {
                    do {
                        output = try decodeModel.prediction(from: provider, options: options)
                    } catch {
                        // Fall back cleanly if Core ML rejects custom outputBackings on this OS/device.
                        predictionOptions = nil
                        output = try decodeModel.prediction(from: provider)
                    }
                } else {
                    output = try decodeModel.prediction(from: provider)
                }

                guard let newK = output.featureValue(for: "new_k")?.multiArrayValue,
                      let newV = output.featureValue(for: "new_v")?.multiArrayValue,
                      let newConv = output.featureValue(for: "new_conv_states")?.multiArrayValue else {
                    throw LocalCleanupRuntimeError.missingOutput("state")
                }
                try Self.scatterKV(from: newK, into: kPtr, pos: slot, arch: arch)
                try Self.scatterKV(from: newV, into: vPtr, pos: slot, arch: arch)
                try Self.copyConvStates(from: newConv, into: convPtr, count: convCount, arch: arch)

                guard computeNextToken else { return 0 }
                return try Self.argmaxChunkedLogits(
                    from: output,
                    chunkSizes: arch.chunkSizes,
                    scratch: &chunkLogitsScratch
                )
            }
        }

        // Prefill prompt tokens (chunked left-padded ANE prefill when available, else S=1 fallback).
        let prefillStart = ContinuousClock.now
        var usedChunkedPrefill = false
        var nextToken = 0
        let pad: Int
        var slot: Int
        var rpos: Int

        if let prefillModel = prefill.model, prefill.chunkLen > 1, promptIDs.count > 1 {
            let chunkLen = prefill.chunkLen
            let prefixCount = promptIDs.count - 1
            let lastTokenID = Int(promptIDs[prefixCount])
            let numChunks = (prefixCount + chunkLen - 1) / chunkLen
            let totalPre = numChunks * chunkLen
            let leftPad = totalPre - prefixCount

            if totalPre < arch.maxSeqLen {
                usedChunkedPrefill = true
                try autoreleasepool {
                    let hChunk = try MLMultiArray(
                        shape: [1, NSNumber(value: chunkLen), NSNumber(value: arch.hiddenSize)],
                        dataType: .float16
                    )
                    let cfChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: arch.headDim)],
                        dataType: .float16
                    )
                    let sfChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: arch.headDim)],
                        dataType: .float16
                    )
                    let biasRowLen = arch.maxSeqLen + chunkLen
                    let bfChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: biasRowLen)],
                        dataType: .float16
                    )

                    let hChunkPtr = hChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * arch.hiddenSize)
                    let cfPtr = cfChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * arch.headDim)
                    let sfPtr = sfChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * arch.headDim)
                    let bfPtr = bfChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * biasRowLen)

                    var prefillFeatures: [String: Any] = [
                        "hidden_states": MLFeatureValue(multiArray: hChunk),
                        "rope_cos_full": MLFeatureValue(multiArray: cfChunk),
                        "rope_sin_full": MLFeatureValue(multiArray: sfChunk),
                        "attn_bias_full": MLFeatureValue(multiArray: bfChunk),
                        "k_cache": MLFeatureValue(multiArray: kCache),
                        "v_cache": MLFeatureValue(multiArray: vCache),
                        "conv_states": MLFeatureValue(multiArray: convStates),
                    ]

                    var csPtr: UnsafeMutablePointer<Float16>?
                    var ssPtr: UnsafeMutablePointer<Float16>?
                    var bsPtr: UnsafeMutablePointer<Float16>?
                    if hasSlidingAttention {
                        let csChunk = try MLMultiArray(
                            shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: arch.headDim)],
                            dataType: .float16
                        )
                        let ssChunk = try MLMultiArray(
                            shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: arch.headDim)],
                            dataType: .float16
                        )
                        let bsChunk = try MLMultiArray(
                            shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: biasRowLen)],
                            dataType: .float16
                        )
                        csPtr = csChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * arch.headDim)
                        ssPtr = ssChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * arch.headDim)
                        bsPtr = bsChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * biasRowLen)
                        prefillFeatures["rope_cos_sliding"] = MLFeatureValue(multiArray: csChunk)
                        prefillFeatures["rope_sin_sliding"] = MLFeatureValue(multiArray: ssChunk)
                        prefillFeatures["attn_bias_sliding"] = MLFeatureValue(multiArray: bsChunk)
                    }

                    let prefillProvider = try MLDictionaryFeatureProvider(dictionary: prefillFeatures)
                    var prefillOptions = makePrefillPredictionOptions(prefillModel: prefillModel, chunkLen: chunkLen)

                    let hChunkBytes = chunkLen * arch.hiddenSize * MemoryLayout<Float16>.size
                    let ropeChunkBytes = chunkLen * arch.headDim * MemoryLayout<Float16>.size
                    let ropeRowBytes = arch.headDim * MemoryLayout<Float16>.size
                    let biasTotalCount = chunkLen * biasRowLen

                    for ci in 0..<numChunks {
                        try Task.checkCancellation()
                        let slotStart = ci * chunkLen
                        memset(hChunkPtr, 0, hChunkBytes)
                        memset(cfPtr, 0, ropeChunkBytes)
                        memset(sfPtr, 0, ropeChunkBytes)
                        if let csPtr, let ssPtr {
                            memset(csPtr, 0, ropeChunkBytes)
                            memset(ssPtr, 0, ropeChunkBytes)
                        }
                        for idx in 0..<biasTotalCount {
                            bfPtr[idx] = Self.maskNegInf
                        }
                        if let bsPtr {
                            for idx in 0..<biasTotalCount {
                                bsPtr[idx] = Self.maskNegInf
                            }
                        }

                        for q in 0..<chunkLen {
                            let gpos = slotStart + q
                            let bfRow = bfPtr + q * biasRowLen
                            let bsRow = bsPtr.map { $0 + q * biasRowLen }
                            if gpos < leftPad {
                                bfRow[arch.maxSeqLen + q] = Float16(0.0)
                                bsRow?[arch.maxSeqLen + q] = Float16(0.0)
                            } else {
                                let tokenPos = gpos - leftPad
                                let tid = Int(promptIDs[tokenPos])
                                guard tid >= 0 && tid < arch.vocabSize else {
                                    throw LocalCleanupRuntimeError.nonFiniteLogits
                                }
                                fillTokenEmbedding(
                                    tokenID: tid,
                                    into: hChunkPtr + q * arch.hiddenSize,
                                    scratch: &embedScratch
                                )
                                let ropeByteOffset = tokenPos * ropeRowBytes
                                _ = ropeCosFullData.withUnsafeBytes { raw in
                                    memcpy(cfPtr + q * arch.headDim, raw.baseAddress!.advanced(by: ropeByteOffset), ropeRowBytes)
                                }
                                _ = ropeSinFullData.withUnsafeBytes { raw in
                                    memcpy(sfPtr + q * arch.headDim, raw.baseAddress!.advanced(by: ropeByteOffset), ropeRowBytes)
                                }
                                if let csPtr, let ssPtr, let ropeCosSlidingData, let ropeSinSlidingData {
                                    _ = ropeCosSlidingData.withUnsafeBytes { raw in
                                        memcpy(csPtr + q * arch.headDim, raw.baseAddress!.advanced(by: ropeByteOffset), ropeRowBytes)
                                    }
                                    _ = ropeSinSlidingData.withUnsafeBytes { raw in
                                        memcpy(ssPtr + q * arch.headDim, raw.baseAddress!.advanced(by: ropeByteOffset), ropeRowBytes)
                                    }
                                }

                                if slotStart > leftPad {
                                    for k in leftPad..<slotStart {
                                        bfRow[k] = Float16(0.0)
                                    }
                                    if let bsRow {
                                        let sLo = max(leftPad, gpos - arch.slidingWindow + 1)
                                        if sLo < slotStart {
                                            for k in sLo..<slotStart {
                                                bsRow[k] = Float16(0.0)
                                            }
                                        }
                                    }
                                }
                                let qLo = max(0, leftPad - slotStart)
                                for k in qLo...q {
                                    bfRow[arch.maxSeqLen + k] = Float16(0.0)
                                }
                                if let bsRow {
                                    let qsLo = max(qLo, q - arch.slidingWindow + 1)
                                    for k in qsLo...q {
                                        bsRow[arch.maxSeqLen + k] = Float16(0.0)
                                    }
                                }
                            }
                        }

                        let prefillOut: any MLFeatureProvider
                        if let options = prefillOptions {
                            do {
                                prefillOut = try prefillModel.prediction(from: prefillProvider, options: options)
                            } catch {
                                prefillOptions = nil
                                prefillOut = try prefillModel.prediction(from: prefillProvider)
                            }
                        } else {
                            prefillOut = try prefillModel.prediction(from: prefillProvider)
                        }

                        guard let newK = prefillOut.featureValue(for: "new_k")?.multiArrayValue,
                              let newV = prefillOut.featureValue(for: "new_v")?.multiArrayValue,
                              let newConv = prefillOut.featureValue(for: "new_conv_states")?.multiArrayValue else {
                            throw LocalCleanupRuntimeError.missingOutput("prefill_state")
                        }
                        try Self.scatterKVChunk(from: newK, into: kPtr, slotStart: slotStart, chunkLen: chunkLen, arch: arch)
                        try Self.scatterKVChunk(from: newV, into: vPtr, slotStart: slotStart, chunkLen: chunkLen, arch: arch)
                        try Self.copyConvStates(from: newConv, into: convPtr, count: convCount, arch: arch)
                    }
                }

                if totalPre > leftPad {
                    for k in leftPad..<totalPre {
                        biasFPtr[k] = Float16(0.0)
                    }
                    if let biasSPtr {
                        let sLo = max(leftPad, totalPre - arch.slidingWindow + 1)
                        for k in sLo..<totalPre {
                            biasSPtr[k] = Float16(0.0)
                        }
                    }
                }
                pad = leftPad
                nextToken = try runDecodeStep(
                    tokenID: lastTokenID,
                    slot: totalPre,
                    rpos: prefixCount,
                    pad: leftPad,
                    computeNextToken: true,
                    unmaskPrev: false
                )
                slot = totalPre + 1
                rpos = promptIDs.count
            } else {
                pad = 0
                for (pos, tid) in promptIDs.enumerated() {
                    nextToken = try runDecodeStep(
                        tokenID: Int(tid),
                        slot: pos,
                        rpos: pos,
                        pad: 0,
                        computeNextToken: pos == promptIDs.count - 1
                    )
                }
                slot = promptIDs.count
                rpos = promptIDs.count
            }
        } else {
            pad = 0
            for (pos, tid) in promptIDs.enumerated() {
                nextToken = try runDecodeStep(
                    tokenID: Int(tid),
                    slot: pos,
                    rpos: pos,
                    pad: 0,
                    computeNextToken: pos == promptIDs.count - 1
                )
            }
            slot = promptIDs.count
            rpos = promptIDs.count
        }

        let prefillMs = Self.elapsedMilliseconds(since: prefillStart)

        // Autoregressive greedy decode.
        let decodeStart = ContinuousClock.now
        var generated: [Int32] = []
        generated.reserveCapacity(min(maxNewTokens, 96))
        var prevToken = -1
        var repeatCount = 0

        while generated.count < maxNewTokens && slot < arch.maxSeqLen && rpos < arch.maxSeqLen {
            if eosTokenIDs.contains(nextToken) {
                break
            }
            if nextToken == prevToken {
                repeatCount += 1
                if repeatCount > Self.maxConsecutiveRepeat {
                    let excess = min(generated.count, Self.maxConsecutiveRepeat - 1)
                    if excess > 0 {
                        generated.removeLast(excess)
                    }
                    break
                }
            } else {
                prevToken = nextToken
                repeatCount = 1
            }

            generated.append(Int32(nextToken))
            if let loop = Self.detectNGramLoopTailDetails(in: generated) {
                var shouldBreak = true
                if !rawTranscriptLower.isEmpty {
                    let unitTokens = Array(generated[(generated.count - loop.period)...])
                    let unitText = tokenizer.decode(unitTokens, skipSpecialTokens: true)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    if unitText.count >= 2 {
                        let rawRepeats = Self.countNonOverlappingOccurrences(of: unitText, in: rawTranscriptLower)
                        if rawRepeats >= 3 && loop.repeatCount <= rawRepeats + 1 {
                            shouldBreak = false
                        }
                    }
                }
                if shouldBreak {
                    generated.removeLast(loop.trimCount)
                    break
                }
            }

            if let onPartialText, generated.count >= 4, generated.count % 4 == 0 {
                let partial = ClearDictationConstants.trimmingTrailingTranscriptTag(
                    tokenizer.decodeStreamingPrefix(generated, skipSpecialTokens: true)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    rawTranscript: rawTranscriptLower,
                    includingPartial: true
                )
                if !partial.isEmpty, !partial.hasPrefix("<"), !partial.hasPrefix("\"") {
                    onPartialText(partial)
                }
            }

            nextToken = try runDecodeStep(
                tokenID: nextToken,
                slot: slot,
                rpos: rpos,
                pad: pad,
                computeNextToken: true
            )
            slot += 1
            rpos += 1
        }

        let decodeMs = Self.elapsedMilliseconds(since: decodeStart)
        let telemetry = InferenceTelemetry(
            usedChunkedPrefill: usedChunkedPrefill,
            prefillMs: prefillMs,
            decodeMs: decodeMs,
            promptTokens: promptIDs.count,
            outputTokens: generated.count,
            chunkCount: 1
        )
        return (tokenizer.decode(generated, skipSpecialTokens: true), telemetry)
    }

    // MARK: - Output Normalization & Truncation Guard

    /// Normalizes model output, strips any accidental thinking tags, restores any delimiter tags
    /// that literally appeared in `rawTranscript` or matched snippet expansions, applies shared
    /// cursor/style normalization, and guards against rare catastrophic truncations.
    public static func normalizeOutput(
        _ candidate: String,
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        retrievedTerms: [String] = []
    ) -> String {
        var text = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSnippets = config.effectiveSnippets
        let matchedSnippetExpansions: [String] = effectiveSnippets.compactMap { trigger, expansion in
            let trimmedTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedExpansion = expansion.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTrigger.isEmpty, !trimmedExpansion.isEmpty else { return nil }
            return LocalCleanupPromptBuilder.matchingSnippetRanges(trigger: trimmedTrigger, in: rawTranscript).isEmpty
                ? nil
                : trimmedExpansion
        }
        let literalSources = [rawTranscript] + matchedSnippetExpansions

        let literalMentionsCloseThink = literalSources.contains {
            $0.localizedCaseInsensitiveContains("</think>")
        }
        if !literalMentionsCloseThink,
           let closeThink = text.range(of: "</think>", options: [.caseInsensitive]) {
            text = String(text[closeThink.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Restore `&lt;...>` delimiter escapes ONLY for exact tags / `<|` control markers that
        // literally appeared in `rawTranscript` or a matched snippet expansion.
        if text.contains("&lt;") {
            text = restoreLiteralEscapedDelimiters(in: text, literalSources: literalSources)
        }

        let preserveLiteralTags = literalSources.contains { source in
            source.localizedCaseInsensitiveContains("<output>")
                || source.localizedCaseInsensitiveContains("</output>")
                || source.localizedCaseInsensitiveContains("<transcript>")
                || source.localizedCaseInsensitiveContains("</transcript>")
        }
        let preserveOuterQuotes: Bool = {
            if matchedSnippetExpansions.contains(where: { exp in
                (exp.hasPrefix("\"") && exp.hasSuffix("\""))
                    || (exp.hasPrefix("\u{201C}") && exp.hasSuffix("\u{201D}"))
            }) {
                return true
            }
            let customLower = config.effectiveCustomInstructions.lowercased()
            let mentionsQuotes = customLower.contains("quote") || customLower.contains("quotation")
            guard mentionsQuotes else { return false }
            let forbidsQuotes = customLower.contains("no quote")
                || customLower.contains("no quotation")
                || customLower.contains("without quote")
                || customLower.contains("without quotation")
                || customLower.contains("never wrap")
                || customLower.contains("never use quote")
                || customLower.contains("never use quotation")
                || customLower.contains("don't wrap")
                || customLower.contains("don\u{2019}t wrap")
                || customLower.contains("do not wrap")
                || customLower.contains("don't use quote")
                || customLower.contains("don\u{2019}t use quote")
                || customLower.contains("do not use quote")
                || customLower.contains("don't use quotation")
                || customLower.contains("don\u{2019}t use quotation")
                || customLower.contains("do not use quotation")
                || customLower.contains("avoid quote")
                || customLower.contains("avoid quotation")
            return !forbidsQuotes
        }()

        let normalized = ClearDictationConstants.normalizeAppleCleanupOutput(
            text,
            rawTranscript: rawTranscript,
            cursorContext: cursorContext,
            style: config.style,
            preserveLiteralTags: preserveLiteralTags,
            preserveOuterQuotes: preserveOuterQuotes
        )
        if normalized.isEmpty {
            return rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let vocabTerms = retrievedTerms.isEmpty ? Array(config.effectiveVocabulary.keys) : retrievedTerms
        if isSuspiciousTruncation(
            candidate: normalized,
            rawTranscript: rawTranscript,
            style: config.style,
            snippets: effectiveSnippets
        ) || isCursorParaphraseHallucination(
            candidate: normalized,
            rawTranscript: rawTranscript,
            cursorContext: cursorContext,
            snippets: effectiveSnippets,
            vocabularyTerms: vocabTerms
        ) {
            return rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return config.style == .veryCasual
            ? ClearDictationConstants.restoreSnippetURLCase(
                in: normalized,
                snippets: effectiveSnippets,
                rawTranscript: rawTranscript
            )
            : normalized
    }

    private static func restoreLiteralEscapedDelimiters(
        in text: String,
        literalSources: [String]
    ) -> String {
        var result = text
        if literalSources.contains(where: { $0.contains("<|") }) {
            result = result.replacingOccurrences(of: "&lt;|", with: "<|")
        }
        for tag in LocalCleanupPromptBuilder.protectedTags {
            let openLiteral = "<\(tag)>"
            if literalSources.contains(where: { $0.localizedCaseInsensitiveContains(openLiteral) }) {
                result = result.replacingOccurrences(
                    of: "&lt;\(tag)>",
                    with: openLiteral,
                    options: [.caseInsensitive]
                )
            }
            let closeLiteral = "</\(tag)>"
            if literalSources.contains(where: { $0.localizedCaseInsensitiveContains(closeLiteral) }) {
                result = result.replacingOccurrences(
                    of: "&lt;/\(tag)>",
                    with: closeLiteral,
                    options: [.caseInsensitive]
                )
            }
        }
        return result
    }

    private static let cursorGuardStopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "in", "on", "at", "to", "for", "of", "by", "as",
        "is", "am", "are", "was", "were", "be", "been", "being", "it", "its", "this", "that", "these",
        "those", "i", "me", "my", "we", "us", "our", "you", "your", "he", "him", "his", "she", "her",
        "they", "them", "their", "do", "does", "did", "have", "has", "had", "will", "would", "can",
        "could", "should", "with", "from", "into", "out", "up", "down", "so", "just", "um", "uh",
        "like", "well", "not", "no", "yes",
    ]

    private static let spokenNumberWords: Set<String> = [
        "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety", "hundred", "thousand", "million", "billion", "point", "dot",
        "dollar", "dollars", "cent", "cents", "percent", "double", "triple",
    ]

    private static let singleWordCancellationCues: Set<String> = [
        "scratch", "cancel", "delete", "forget", "nevermind", "actually", "wait", "no",
        "drop", "skip", "nix", "instead", "disregard", "strike", "kill",
    ]

    internal static func containsCancellationCue(in text: String) -> Bool {
        let folded = LocalCleanupPromptBuilder.foldASCII(text)
        var words: [String] = []
        var cur = ""
        for byte in folded.utf8 {
            if byte >= 97 && byte <= 122 {
                cur.append(Character(UnicodeScalar(byte)))
            } else if !cur.isEmpty {
                words.append(cur)
                cur.removeAll(keepingCapacity: true)
            }
        }
        if !cur.isEmpty {
            words.append(cur)
        }
        for i in words.indices {
            if singleWordCancellationCues.contains(words[i]) {
                return true
            }
            if i + 1 < words.count && words[i] == "never" && words[i + 1] == "mind" {
                return true
            }
        }
        return false
    }

    private static func contentWords(in text: String) -> [String] {
        let folded = LocalCleanupPromptBuilder.foldASCII(text)
        var words: [String] = []
        var cur = ""
        for byte in folded.utf8 {
            if (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) {
                cur.append(Character(UnicodeScalar(byte)))
            } else if !cur.isEmpty {
                if cur.count >= 2 && !cursorGuardStopwords.contains(cur) {
                    words.append(cur)
                }
                cur.removeAll(keepingCapacity: true)
            }
        }
        if !cur.isEmpty && cur.count >= 2 && !cursorGuardStopwords.contains(cur) {
            words.append(cur)
        }
        return words
    }

    /// Guards against rare cursor-paraphrase hallucinations where the model echoes `<before>`/`<after>`
    /// instead of cleaning `<transcript>` (introducing content words from cursor context while
    /// retaining fewer than 25% of `rawTranscript`'s non-stopword content words).
    /// Normal cursor-inheritance spelling edits (e.g. inheriting `"AeroSync"` into
    /// `"AeroSync cut sync latency in half."`), fused compound dictionary hits (`"Sky light pay"` ->
    /// `"SkyLightPay"`), and spoken-number-to-digit rewrites are never tripped.
    public static func isCursorParaphraseHallucination(
        candidate: String,
        rawTranscript: String,
        cursorContext: CursorContext?,
        snippets: [String: String] = [:],
        vocabularyTerms: [String] = []
    ) -> Bool {
        guard let cursorContext else { return false }
        let before = cursorContext.beforeCursor.trimmingCharacters(in: .whitespacesAndNewlines)
        let after = cursorContext.afterCursor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !before.isEmpty || !after.isEmpty else { return false }

        let candTrimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let candHasDigits = candTrimmed.contains(where: \.isNumber)
        let rawContentAll = contentWords(in: rawTranscript)
        let rawContent = candHasDigits
            ? rawContentAll.filter { !spokenNumberWords.contains($0) }
            : rawContentAll
        guard rawContent.count >= 2 else { return false }
        let candContent = contentWords(in: candidate)
        guard !candContent.isEmpty else { return false }

        if !snippets.isEmpty,
           snippets.values.contains(where: {
               let exp = $0.trimmingCharacters(in: .whitespacesAndNewlines)
               return !exp.isEmpty && candTrimmed.contains(exp)
           }) {
            return false
        }

        let rawSet = Set(rawContent)
        let cursorSet = Set(contentWords(in: before) + contentWords(in: after))
        guard !cursorSet.isEmpty else { return false }

        let candSet = Set(candContent)
        let introducedFromCursor = candSet.filter { cursorSet.contains($0) && !rawSet.contains($0) }
        guard !introducedFromCursor.isEmpty else { return false }

        // Protect tiny 1–2 content-word utterances where a single cursor-inherited term replaces
        // a misheard compound (e.g. raw "arrow sink" -> candidate "AeroSync").
        if rawContent.count <= 2 && introducedFromCursor.count < 2 {
            return false
        }

        // Check fused multi-word spans in rawTranscript (e.g. "Sky light pay" -> "SkyLightPay")
        // and retrieved dictionary terms so compound spelling fixes count as retained content.
        var fusedRawSpans = Set<String>()
        if rawContent.count >= 2 {
            for i in 0..<(rawContent.count - 1) {
                fusedRawSpans.insert(rawContent[i] + rawContent[i + 1])
                if i + 2 < rawContent.count {
                    fusedRawSpans.insert(rawContent[i] + rawContent[i + 1] + rawContent[i + 2])
                }
            }
        }
        let vocabCleanSet = Set(vocabularyTerms.map { LocalCleanupSpanRetriever.cleanAlnum($0) }.filter { $0.count >= 3 })
        if introducedFromCursor.allSatisfy({ fusedRawSpans.contains($0) || vocabCleanSet.contains($0) }) {
            let fusedCoversRaw = rawContent.indices.contains { idx in
                if idx + 1 < rawContent.count && candSet.contains(rawContent[idx] + rawContent[idx + 1]) { return true }
                if idx + 2 < rawContent.count && candSet.contains(rawContent[idx] + rawContent[idx + 1] + rawContent[idx + 2]) { return true }
                return false
            }
            if fusedCoversRaw {
                return false
            }
        }

        let retainedCount = rawContent.filter { rawWord in
            if candSet.contains(rawWord) { return true }
            if rawWord.count >= 5 {
                let prefix = rawWord.prefix(4)
                return candSet.contains(where: { $0.count >= 4 && $0.hasPrefix(prefix) })
            }
            return false
        }.count

        return retainedCount * 4 < rawContent.count
    }

    /// Catches extreme collapse (e.g. a 12-word sentence collapsing to a single acronym like "HIPAA")
    /// when no self-correction cancellation cue, concise style, spoken-digit compression, or snippet
    /// expansion explains it.
    public static func isSuspiciousTruncation(
        candidate: String,
        rawTranscript: String,
        style: DictationStyle,
        snippets: [String: String] = [:]
    ) -> Bool {
        guard style != .conciseChat else { return false }
        let rawTrimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let candTrimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else { return false }
        if candTrimmed.isEmpty { return true }

        let rawWords = rawTrimmed.split(whereSeparator: \.isWhitespace)
        let candWords = candTrimmed.split(whereSeparator: \.isWhitespace)
        guard rawWords.count >= 8,
              candWords.count <= 2,
              candTrimmed.count * 5 < rawTrimmed.count else {
            return false
        }

        // If the raw transcript includes a spoken cancellation/self-correction cue (even followed by
        // punctuation such as commas or em-dashes), short output can legitimately result from
        // cancelling most of the utterance.
        if containsCancellationCue(in: rawTrimmed) {
            return false
        }

        // Spoken digit/code sequences (e.g. "Three seven eight eight seven three seven eight" ->
        // "37887378") legitimately compress by >5x in character count.
        if candTrimmed.contains(where: \.isNumber) {
            let cleanRawWords = rawWords.map { LocalCleanupSpanRetriever.cleanAlnum(String($0)) }.filter { !$0.isEmpty }
            let numericCount = cleanRawWords.filter { spokenNumberWords.contains($0) || $0.allSatisfy(\.isNumber) }.count
            if !cleanRawWords.isEmpty && numericCount * 2 >= cleanRawWords.count {
                return false
            }
        }

        // If a snippet expansion matches the output, do not treat it as truncation.
        if snippets.values.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == candTrimmed }) {
            return false
        }

        return true
    }

    // MARK: - Low-Level Tensor & Vectorized Helpers

    /// Unpacks a signed two's-complement 4-bit embedding row (low nibble = even index, high nibble
    /// = odd index) and multiplies by the per-row FP16 scale, bit-exact with Core ML `int4_pc`.
    public static func decodeInt4EmbeddingRow(
        packed: UnsafeBufferPointer<UInt8>,
        scale: Float16,
        into dest: UnsafeMutableBufferPointer<Float16>
    ) {
        let pairCount = min(packed.count, dest.count / 2)
        let s = Float(scale)
        for i in 0..<pairCount {
            let byte = packed[i]
            let lo = Int8(bitPattern: (byte & 0x0F) << 4) >> 4
            let hi = Int8(bitPattern: byte & 0xF0) >> 4
            dest[i &* 2] = Float16(Float(lo) * s)
            dest[i &* 2 &+ 1] = Float16(Float(hi) * s)
        }
    }

    private func fillTokenEmbedding(tokenID: Int, into dest: UnsafeMutablePointer<Float16>, scratch: inout [Float]) {
        let scale16: Float16 = embedScalesData.withUnsafeBytes { raw in
            raw.bindMemory(to: Float16.self)[tokenID]
        }
        let count = architecture.hiddenSize

        switch embedDType {
        case .int4:
            let packedStride = count / 2
            embedTokensData.withUnsafeBytes { raw in
                let row = raw.baseAddress!
                    .advanced(by: tokenID * packedStride)
                    .assumingMemoryBound(to: UInt8.self)
                Self.decodeInt4EmbeddingRow(
                    packed: UnsafeBufferPointer(start: row, count: packedStride),
                    scale: scale16,
                    into: UnsafeMutableBufferPointer(start: dest, count: count)
                )
            }

        case .int8:
            var scale = Float(scale16)
            embedTokensData.withUnsafeBytes { raw in
                let row = raw.baseAddress!
                    .advanced(by: tokenID * count)
                    .assumingMemoryBound(to: Int8.self)
                var vectorized = false
                scratch.withUnsafeMutableBufferPointer { buf in
                    guard let dstF32 = buf.baseAddress else { return }
                    vDSP_vflt8(row, 1, dstF32, 1, vDSP_Length(count))
                    vDSP_vsmul(dstF32, 1, &scale, dstF32, 1, vDSP_Length(count))
                    var src = vImage_Buffer(
                        data: UnsafeMutableRawPointer(dstF32),
                        height: 1,
                        width: vImagePixelCount(count),
                        rowBytes: count * MemoryLayout<Float>.size
                    )
                    var dst = vImage_Buffer(
                        data: UnsafeMutableRawPointer(dest),
                        height: 1,
                        width: vImagePixelCount(count),
                        rowBytes: count * MemoryLayout<Float16>.size
                    )
                    vectorized = (vImageConvert_PlanarFtoPlanar16F(&src, &dst, 0) == kvImageNoError)
                }
                if !vectorized {
                    for j in 0..<count {
                        dest[j] = Float16(Float(row[j]) * scale)
                    }
                }
            }
        }
    }

    private func makeDecodePredictionOptions() -> MLPredictionOptions? {
        let arch = architecture
        let outputs = decodeModel.modelDescription.outputDescriptionsByName
        guard let nkDesc = outputs["new_k"]?.multiArrayConstraint,
              let nvDesc = outputs["new_v"]?.multiArrayConstraint,
              let convDesc = outputs["new_conv_states"]?.multiArrayConstraint else {
            return nil
        }
        let kvShape: [NSNumber] = [
            NSNumber(value: arch.numAttnLayers),
            NSNumber(value: arch.numKVHeads),
            1,
            NSNumber(value: arch.headDim),
        ]
        let convShape: [NSNumber] = [
            NSNumber(value: arch.numConvLayers),
            NSNumber(value: arch.hiddenSize),
            NSNumber(value: arch.convStateWidth),
        ]
        guard let nkBacking = try? MLMultiArray(shape: kvShape, dataType: nkDesc.dataType),
              let nvBacking = try? MLMultiArray(shape: kvShape, dataType: nvDesc.dataType),
              let convBacking = try? MLMultiArray(shape: convShape, dataType: convDesc.dataType) else {
            return nil
        }

        var backings: [String: Any] = [
            "new_k": nkBacking,
            "new_v": nvBacking,
            "new_conv_states": convBacking,
        ]
        for (c, expectedSize) in arch.chunkSizes.enumerated() {
            let name = "logits_\(c)"
            guard let desc = outputs[name]?.multiArrayConstraint else { return nil }
            let shape = desc.shape.isEmpty
                ? [1, 1, NSNumber(value: expectedSize)]
                : desc.shape
            guard let backing = try? MLMultiArray(shape: shape, dataType: desc.dataType) else {
                return nil
            }
            backings[name] = backing
        }

        let options = MLPredictionOptions()
        options.outputBackings = backings
        return options
    }

    private func makePrefillPredictionOptions(prefillModel: MLModel, chunkLen: Int) -> MLPredictionOptions? {
        let arch = architecture
        let outputs = prefillModel.modelDescription.outputDescriptionsByName
        guard let nkDesc = outputs["new_k"]?.multiArrayConstraint,
              let nvDesc = outputs["new_v"]?.multiArrayConstraint,
              let convDesc = outputs["new_conv_states"]?.multiArrayConstraint else {
            return nil
        }
        let kvShape: [NSNumber] = [
            NSNumber(value: arch.numAttnLayers),
            NSNumber(value: arch.numKVHeads),
            NSNumber(value: chunkLen),
            NSNumber(value: arch.headDim),
        ]
        let convShape: [NSNumber] = [
            NSNumber(value: arch.numConvLayers),
            NSNumber(value: arch.hiddenSize),
            NSNumber(value: arch.convStateWidth),
        ]
        guard let nkBacking = try? MLMultiArray(shape: kvShape, dataType: nkDesc.dataType),
              let nvBacking = try? MLMultiArray(shape: kvShape, dataType: nvDesc.dataType),
              let convBacking = try? MLMultiArray(shape: convShape, dataType: convDesc.dataType) else {
            return nil
        }
        let options = MLPredictionOptions()
        options.outputBackings = [
            "new_k": nkBacking,
            "new_v": nvBacking,
            "new_conv_states": convBacking,
        ]
        return options
    }

    private static func scatterKVChunk(
        from src: MLMultiArray,
        into dst: UnsafeMutablePointer<Float16>,
        slotStart: Int,
        chunkLen: Int,
        arch: ArchitectureConfig
    ) throws {
        let shape = src.shape
        let strides = src.strides
        guard shape.count == 4,
              strides.count == 4,
              shape[0].intValue == arch.numAttnLayers,
              shape[1].intValue == arch.numKVHeads,
              shape[2].intValue == chunkLen,
              shape[3].intValue == arch.headDim,
              slotStart >= 0,
              slotStart + chunkLen <= arch.maxSeqLen else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }

        let s0 = strides[0].intValue
        let s1 = strides[1].intValue
        let s2 = strides[2].intValue
        let s3 = strides[3].intValue
        let chunkElems = chunkLen * arch.headDim
        let chunkBytes = chunkElems * MemoryLayout<Float16>.size
        let layerHeads = arch.numAttnLayers * arch.numKVHeads

        if src.dataType == .float16,
           s3 == 1,
           s2 == arch.headDim,
           s1 == chunkElems,
           s0 == arch.numKVHeads * chunkElems {
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: layerHeads * chunkElems)
            for lh in 0..<layerHeads {
                memcpy(
                    dst + (lh * arch.maxSeqLen + slotStart) * arch.headDim,
                    srcPtr + lh * chunkElems,
                    chunkBytes
                )
            }
            return
        }

        let srcSpan = (arch.numAttnLayers - 1) * s0
            + (arch.numKVHeads - 1) * s1
            + (chunkLen - 1) * s2
            + (arch.headDim - 1) * s3 + 1
        switch src.dataType {
        case .float16:
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: srcSpan)
            for l in 0..<arch.numAttnLayers {
                for h in 0..<arch.numKVHeads {
                    let dstHead = dst + ((l * arch.numKVHeads + h) * arch.maxSeqLen + slotStart) * arch.headDim
                    let headBase = l * s0 + h * s1
                    for t in 0..<chunkLen {
                        let dstRow = dstHead + t * arch.headDim
                        let rowBase = headBase + t * s2
                        for d in 0..<arch.headDim {
                            dstRow[d] = srcPtr[rowBase + d * s3]
                        }
                    }
                }
            }
        case .float32:
            let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: srcSpan)
            for l in 0..<arch.numAttnLayers {
                for h in 0..<arch.numKVHeads {
                    let dstHead = dst + ((l * arch.numKVHeads + h) * arch.maxSeqLen + slotStart) * arch.headDim
                    let headBase = l * s0 + h * s1
                    for t in 0..<chunkLen {
                        let dstRow = dstHead + t * arch.headDim
                        let rowBase = headBase + t * s2
                        for d in 0..<arch.headDim {
                            dstRow[d] = Float16(srcPtr[rowBase + d * s3])
                        }
                    }
                }
            }
        default:
            throw LocalCleanupRuntimeError.invalidModelShape
        }
    }

    private static func scatterKV(
        from src: MLMultiArray,
        into dst: UnsafeMutablePointer<Float16>,
        pos: Int,
        arch: ArchitectureConfig
    ) throws {
        let shape = src.shape
        let strides = src.strides
        guard shape.count == 4,
              strides.count == 4,
              shape[0].intValue == arch.numAttnLayers,
              shape[1].intValue == arch.numKVHeads,
              shape[2].intValue == 1,
              shape[3].intValue == arch.headDim else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }

        let s0 = strides[0].intValue
        let s1 = strides[1].intValue
        let s3 = strides[3].intValue
        let rowBytes = arch.headDim * MemoryLayout<Float16>.size
        let layerHeads = arch.numAttnLayers * arch.numKVHeads

        if src.dataType == .float16, s3 == 1, s1 == arch.headDim, s0 == arch.numKVHeads * arch.headDim {
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: layerHeads * arch.headDim)
            for lh in 0..<layerHeads {
                memcpy(dst + (lh * arch.maxSeqLen + pos) * arch.headDim, srcPtr + lh * arch.headDim, rowBytes)
            }
            return
        }

        let srcSpan = (arch.numAttnLayers - 1) * s0 + (arch.numKVHeads - 1) * s1 + (arch.headDim - 1) * s3 + 1
        switch src.dataType {
        case .float16:
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: srcSpan)
            for l in 0..<arch.numAttnLayers {
                for h in 0..<arch.numKVHeads {
                    let dstRow = dst + ((l * arch.numKVHeads + h) * arch.maxSeqLen + pos) * arch.headDim
                    let base = l * s0 + h * s1
                    for d in 0..<arch.headDim {
                        dstRow[d] = srcPtr[base + d * s3]
                    }
                }
            }
        case .float32:
            let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: srcSpan)
            for l in 0..<arch.numAttnLayers {
                for h in 0..<arch.numKVHeads {
                    let dstRow = dst + ((l * arch.numKVHeads + h) * arch.maxSeqLen + pos) * arch.headDim
                    let base = l * s0 + h * s1
                    for d in 0..<arch.headDim {
                        dstRow[d] = Float16(srcPtr[base + d * s3])
                    }
                }
            }
        default:
            throw LocalCleanupRuntimeError.invalidModelShape
        }
    }

    private static func copyConvStates(
        from src: MLMultiArray,
        into dst: UnsafeMutablePointer<Float16>,
        count: Int,
        arch: ArchitectureConfig
    ) throws {
        let shape = src.shape
        let strides = src.strides
        guard shape.count == 3,
              strides.count == 3,
              shape[0].intValue == arch.numConvLayers,
              shape[1].intValue == arch.hiddenSize,
              shape[2].intValue == arch.convStateWidth else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }

        let s0 = strides[0].intValue
        let s1 = strides[1].intValue
        let s2 = strides[2].intValue

        if src.dataType == .float16, s2 == 1, s1 == arch.convStateWidth, s0 == arch.hiddenSize * arch.convStateWidth {
            memcpy(dst, src.dataPointer, count * MemoryLayout<Float16>.size)
            return
        }

        let srcSpan = (arch.numConvLayers - 1) * s0 + (arch.hiddenSize - 1) * s1 + (arch.convStateWidth - 1) * s2 + 1
        var outIdx = 0
        switch src.dataType {
        case .float16:
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: srcSpan)
            for l in 0..<arch.numConvLayers {
                for h in 0..<arch.hiddenSize {
                    let base = l * s0 + h * s1
                    for k in 0..<arch.convStateWidth {
                        dst[outIdx] = srcPtr[base + k * s2]
                        outIdx += 1
                    }
                }
            }
        case .float32:
            let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: srcSpan)
            for l in 0..<arch.numConvLayers {
                for h in 0..<arch.hiddenSize {
                    let base = l * s0 + h * s1
                    for k in 0..<arch.convStateWidth {
                        dst[outIdx] = Float16(srcPtr[base + k * s2])
                        outIdx += 1
                    }
                }
            }
        default:
            throw LocalCleanupRuntimeError.invalidModelShape
        }
    }

    private static func argmaxChunkedLogits(
        from output: any MLFeatureProvider,
        chunkSizes: [Int],
        scratch: inout [Float]
    ) throws -> Int {
        var bestVal = -Float.infinity
        var bestID = 0
        var offset = 0

        for (c, expectedSize) in chunkSizes.enumerated() {
            let name = "logits_\(c)"
            guard let arr = output.featureValue(for: name)?.multiArrayValue else {
                throw LocalCleanupRuntimeError.missingOutput(name)
            }
            let (chunkMaxVal, chunkMaxIdx, n) = try argmaxSingleChunk(
                arr,
                expectedChunkSize: expectedSize,
                scratch: &scratch
            )
            if chunkMaxVal > bestVal {
                bestVal = chunkMaxVal
                bestID = offset + chunkMaxIdx
            }
            offset += n
        }
        guard bestVal.isFinite else {
            throw LocalCleanupRuntimeError.nonFiniteLogits
        }
        return bestID
    }

    private static func argmaxSingleChunk(
        _ logits: MLMultiArray,
        expectedChunkSize: Int,
        scratch: inout [Float]
    ) throws -> (value: Float, index: Int, count: Int) {
        guard let lastDim = logits.shape.last else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }
        let n = lastDim.intValue
        guard n == expectedChunkSize else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }
        for i in 0..<(logits.shape.count - 1) where logits.shape[i].intValue != 1 {
            throw LocalCleanupRuntimeError.invalidModelShape
        }
        let stride = logits.strides.last?.intValue ?? 1
        guard stride > 0 else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }
        let span = (n - 1) * stride + 1

        if logits.dataType == .float16 {
            if stride == 1 {
                if scratch.count != n {
                    scratch = [Float](repeating: 0, count: n)
                }
                let status: vImage_Error = scratch.withUnsafeMutableBytes { dstRaw in
                    var src = vImage_Buffer(
                        data: logits.dataPointer,
                        height: 1,
                        width: vImagePixelCount(n),
                        rowBytes: n * MemoryLayout<Float16>.size
                    )
                    var dst = vImage_Buffer(
                        data: dstRaw.baseAddress!,
                        height: 1,
                        width: vImagePixelCount(n),
                        rowBytes: n * MemoryLayout<Float>.size
                    )
                    return vImageConvert_Planar16FtoPlanarF(&src, &dst, 0)
                }
                if status == kvImageNoError {
                    var sum: Float = 0
                    vDSP_sve(scratch, 1, &sum, vDSP_Length(n))
                    guard sum.isFinite else {
                        throw LocalCleanupRuntimeError.nonFiniteLogits
                    }
                    var maxVal: Float = 0
                    var maxIdx: vDSP_Length = 0
                    vDSP_maxvi(scratch, 1, &maxVal, &maxIdx, vDSP_Length(n))
                    return (maxVal, Int(maxIdx), n)
                }
            }

            var bestIdx = 0
            var bestVal = -Float.infinity
            let ptr = logits.dataPointer.bindMemory(to: Float16.self, capacity: span)
            for i in 0..<n {
                let v = Float(ptr[i * stride])
                guard v.isFinite else { throw LocalCleanupRuntimeError.nonFiniteLogits }
                if v > bestVal {
                    bestVal = v
                    bestIdx = i
                }
            }
            return (bestVal, bestIdx, n)
        }

        if logits.dataType == .float32 {
            var bestIdx = 0
            var bestVal = -Float.infinity
            let ptr = logits.dataPointer.bindMemory(to: Float.self, capacity: span)
            for i in 0..<n {
                let v = ptr[i * stride]
                guard v.isFinite else { throw LocalCleanupRuntimeError.nonFiniteLogits }
                if v > bestVal {
                    bestVal = v
                    bestIdx = i
                }
            }
            return (bestVal, bestIdx, n)
        }

        throw LocalCleanupRuntimeError.invalidModelShape
    }

    static func detectNGramLoopTail(in tokens: [Int32]) -> Int? {
        detectNGramLoopTailDetails(in: tokens)?.trimCount
    }

    static func detectNGramLoopTailDetails(in tokens: [Int32]) -> (period: Int, repeatCount: Int, trimCount: Int)? {
        let count = tokens.count
        for period in 2...4 {
            let required = period * maxNGramRepeatCount
            guard count >= required else { continue }
            let unitStart = count - period
            var repeats = 1
            while count - (repeats + 1) * period >= 0 {
                let prevStart = count - (repeats + 1) * period
                var match = true
                for i in 0..<period where tokens[prevStart + i] != tokens[unitStart + i] {
                    match = false
                    break
                }
                if match {
                    repeats += 1
                } else {
                    break
                }
            }
            if repeats >= maxNGramRepeatCount {
                return (period, repeats, period * (repeats - 1))
            }
        }
        return nil
    }

    private static func countNonOverlappingOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchStart = haystack.startIndex
        while let found = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = found.upperBound
        }
        return count
    }

    internal static func splitLongTranscript(
        _ text: String,
        tokenizer: LocalCleanupTokenizer,
        maxTokensPerChunk: Int
    ) -> [String] {
        // Split only at genuine sentence endings (`.` / `?` / `!` at end-of-string or followed by
        // whitespace, or `\n`) so emails (`a@b.com`), domains (`foo.io`), decimals (`$2.50`), and
        // version numbers (`iOS 27.2`) are never broken apart.
        var sentences: [String] = []
        var current = ""
        let chars = Array(text)
        for idx in chars.indices {
            let ch = chars[idx]
            current.append(ch)
            let isSentenceBoundary: Bool
            if ch == "\n" {
                isSentenceBoundary = true
            } else if ch == "." || ch == "?" || ch == "!" {
                let nextIsEndOrWhitespace = (idx + 1 == chars.count) || chars[idx + 1].isWhitespace
                isSentenceBoundary = nextIsEndOrWhitespace
            } else {
                isSentenceBoundary = false
            }
            if isSentenceBoundary {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    sentences.append(trimmed)
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        let trailing = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty {
            sentences.append(trailing)
        }
        if sentences.isEmpty {
            return [text]
        }

        var chunks: [String] = []
        var buffer = ""
        for sentence in sentences {
            let candidate = buffer.isEmpty ? sentence : "\(buffer) \(sentence)"
            if tokenizer.encode(candidate).count <= maxTokensPerChunk {
                buffer = candidate
            } else {
                if !buffer.isEmpty {
                    chunks.append(buffer)
                    buffer = ""
                }
                if tokenizer.encode(sentence).count <= maxTokensPerChunk {
                    buffer = sentence
                } else {
                    // Very long run-on sentence without punctuation: split on word boundaries.
                    let words = sentence.split(whereSeparator: \.isWhitespace).map(String.init)
                    var wordBuf = ""
                    for w in words {
                        let next = wordBuf.isEmpty ? w : "\(wordBuf) \(w)"
                        if tokenizer.encode(next).count <= maxTokensPerChunk {
                            wordBuf = next
                        } else {
                            if !wordBuf.isEmpty {
                                chunks.append(wordBuf)
                            }
                            wordBuf = w
                        }
                    }
                    if !wordBuf.isEmpty {
                        buffer = wordBuf
                    }
                }
            }
        }
        if !buffer.isEmpty {
            chunks.append(buffer)
        }
        return chunks.isEmpty ? [text] : chunks
    }

    private static func mapFile(_ url: URL, expectedBytes: Int) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == expectedBytes else {
            throw LocalCleanupRuntimeError.invalidResourceSize(
                "\(url.lastPathComponent): expected \(expectedBytes) bytes, got \(data.count)"
            )
        }
        return data
    }

    private static func matchesShape(_ model: MLModel, input name: String, expected: [Int]) -> Bool {
        guard let constraint = model.modelDescription.inputDescriptionsByName[name]?.multiArrayConstraint else {
            return false
        }
        return constraint.shape.map(\.intValue) == expected
    }
}

/// Serialized actor cache for `LocalCleanupRuntime` with idle eviction (`300 s`),
/// off-actor serialized loading & inference, single-owner in-gate runtime commit,
/// `evictionEpoch` reentrancy protection, and keyboard Jetsam crash-guard integration.
public actor LocalCleanupRuntimeCache {
    public static let shared = LocalCleanupRuntimeCache(coordinator: .shared)
    public static let defaultIdleTTL: Duration = .seconds(300)
    private static let deferredIdleRetryDelay: Duration = .seconds(5)
    /// Dedicated non-cooperative GCD queue for the ~20 s background `prefill` Core ML compile
    /// so synchronous `MLModel(contentsOf:)` XPC work never occupies a Swift Concurrency
    /// cooperative thread inside the keyboard extension.
    nonisolated private static let backgroundPrefillQueue = DispatchQueue(
        label: "wehbellc.ClearDictation.localCleanup.bgPrefill",
        qos: .default
    )

    public struct CleanOutput: Equatable, Sendable {
        public let text: String
        public let metrics: LocalCleanupMetrics

        public init(text: String, metrics: LocalCleanupMetrics) {
            self.text = text
            self.metrics = metrics
        }
    }

    private struct LoadTelemetry: Sendable {
        var attempts: Int = 0
        var evictedPeerBeforeLoad: Bool = false
        var retriedAfterPeerEviction: Bool = false
        var preLoadAvailableMB: Int?
        var postLoadAvailableMB: Int?
        var postLoadNeuralMB: Int?
    }

    private struct LoadResultValue: Sendable {
        let runtime: LocalCleanupRuntime?
        let telemetry: LoadTelemetry
    }

    private enum CommitOutcome: Sendable {
        case committed
        case ephemeralNotCached
        case warmedOnDiskReleased
        case evicted
    }

    private struct LoadCoordinationState {
        var notedLaunch = false
        var isLoading = false
    }

    private final class InFlightLoad {
        let id: UUID
        let installed: LocalCleanupModelStore.Installed
        let epoch: UInt64
        let isColdPrewarm: Bool
        let startedAsWarmSpeculativePrewarm: Bool
        let hasLiveCleanupRequest: OSAllocatedUnfairLock<Bool>
        let allowPrewarmAbort: OSAllocatedUnfairLock<Bool>
        let allowPeerEviction: OSAllocatedUnfairLock<Bool>
        var receivedMemoryWarning = false
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<LoadResultValue, Error>] = [:]
        var terminalResult: Result<LoadResultValue, Error>?

        init(
            id: UUID,
            installed: LocalCleanupModelStore.Installed,
            epoch: UInt64,
            isColdPrewarm: Bool = false,
            startedAsWarmSpeculativePrewarm: Bool = false,
            hasLiveCleanupRequest: Bool = false,
            allowPrewarmAbort: Bool,
            allowPeerEviction: Bool = true
        ) {
            self.id = id
            self.installed = installed
            self.epoch = epoch
            self.isColdPrewarm = isColdPrewarm
            self.startedAsWarmSpeculativePrewarm = startedAsWarmSpeculativePrewarm
            self.hasLiveCleanupRequest = OSAllocatedUnfairLock(initialState: hasLiveCleanupRequest)
            self.allowPrewarmAbort = OSAllocatedUnfairLock(initialState: allowPrewarmAbort)
            self.allowPeerEviction = OSAllocatedUnfairLock(initialState: allowPeerEviction)
        }
    }

    private final class UncheckedModelBox: @unchecked Sendable {
        let model: MLModel

        init(_ model: MLModel) {
            self.model = model
        }
    }

    internal struct LoadPlan: Equatable, Sendable {
        let shouldLoadPrefill: Bool
        let parallelMultiFunctionLoad: Bool
    }

    private final class BackgroundPrefillFlight {
        let id: UUID
        let installed: LocalCleanupModelStore.Installed
        let startEpoch: UInt64
        let receivedMemoryWarning = OSAllocatedUnfairLock<Bool>(initialState: false)
        let cancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        var task: Task<Bool, Never>?

        init(
            id: UUID,
            installed: LocalCleanupModelStore.Installed,
            startEpoch: UInt64
        ) {
            self.id = id
            self.installed = installed
            self.startEpoch = startEpoch
        }
    }

    private var cachedInstalled: LocalCleanupModelStore.Installed?
    private var cachedRuntime: LocalCleanupRuntime?
    private var evictionTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var evictionEpoch: UInt64 = 0
    private var inFlightLoad: InFlightLoad?
    private var backgroundPrefillFlight: BackgroundPrefillFlight?
    private var lastCleanWorkTask: Task<Void, Never>?
    private var activeCleanCount = 0

    nonisolated private let coordinator: OnDeviceModelCoordinator
    nonisolated private let idleTTL: Duration
    nonisolated private let isRuntimeWarmed: @Sendable (String) -> Bool
    nonisolated private let markRuntimeWarmed: @Sendable (String) -> Void
    nonisolated private let isPrefillWarmed: @Sendable (String) -> Bool
    nonisolated private let markPrefillWarmed: @Sendable (String) -> Void
    nonisolated private let setPrefillWarmupInProgress: @Sendable (Bool) -> Void
    nonisolated private let isCompanionWarmupInProgress: @Sendable () -> Bool
    nonisolated private let tryAcquirePrefillLease: @Sendable () -> OnDeviceANECompileLease.Token?
    nonisolated private let releasePrefillLease: @Sendable (OnDeviceANECompileLease.Token) -> Void
    nonisolated private let deferColdPrefill: Bool
    nonisolated private let loadCoordination = OSAllocatedUnfairLock(initialState: LoadCoordinationState())

    /// Creates a cache bound explicitly to `coordinator` so tests with isolated coordinators never
    /// overwrite `OnDeviceModelCoordinator.shared`'s registered evictor.
    public init(
        coordinator: OnDeviceModelCoordinator,
        idleTTL: Duration = defaultIdleTTL
    ) {
        self.init(
            coordinator: coordinator,
            idleTTL: idleTTL,
            isRuntimeWarmed: { LocalCleanupModelStore.isKeyboardRuntimeWarmed(for: $0) },
            markRuntimeWarmed: { LocalCleanupModelStore.markKeyboardRuntimeWarmed(for: $0) },
            isPrefillWarmed: { LocalCleanupModelStore.isKeyboardPrefillWarmed(for: $0) },
            markPrefillWarmed: { LocalCleanupModelStore.markKeyboardPrefillWarmed(for: $0) },
            setPrefillWarmupInProgress: { LocalCleanupModelStore.setKeyboardPrefillWarmupInProgress($0) },
            isCompanionWarmupInProgress: { CohereNanoModelStore.isCompanionWarmupInProgress() },
            tryAcquirePrefillLease: { OnDeviceANECompileLease.tryAcquire(owner: .keyboardPrefill) },
            releasePrefillLease: { OnDeviceANECompileLease.release($0) },
            deferColdPrefill: false
        )
    }

    internal init(
        coordinator: OnDeviceModelCoordinator,
        idleTTL: Duration = defaultIdleTTL,
        isRuntimeWarmed: @escaping @Sendable (String) -> Bool,
        markRuntimeWarmed: @escaping @Sendable (String) -> Void = { LocalCleanupModelStore.markKeyboardRuntimeWarmed(for: $0) },
        isPrefillWarmed: @escaping @Sendable (String) -> Bool = { LocalCleanupModelStore.isKeyboardPrefillWarmed(for: $0) },
        markPrefillWarmed: @escaping @Sendable (String) -> Void = { LocalCleanupModelStore.markKeyboardPrefillWarmed(for: $0) },
        setPrefillWarmupInProgress: @escaping @Sendable (Bool) -> Void = { LocalCleanupModelStore.setKeyboardPrefillWarmupInProgress($0) },
        isCompanionWarmupInProgress: @escaping @Sendable () -> Bool = { CohereNanoModelStore.isCompanionWarmupInProgress() },
        tryAcquirePrefillLease: @escaping @Sendable () -> OnDeviceANECompileLease.Token? = {
            OnDeviceANECompileLease.tryAcquire(owner: .keyboardPrefill)
        },
        releasePrefillLease: @escaping @Sendable (OnDeviceANECompileLease.Token) -> Void = {
            OnDeviceANECompileLease.release($0)
        },
        deferColdPrefill: Bool = false
    ) {
        self.coordinator = coordinator
        self.idleTTL = idleTTL
        self.isRuntimeWarmed = isRuntimeWarmed
        self.markRuntimeWarmed = markRuntimeWarmed
        self.isPrefillWarmed = isPrefillWarmed
        self.markPrefillWarmed = markPrefillWarmed
        self.setPrefillWarmupInProgress = setPrefillWarmupInProgress
        self.isCompanionWarmupInProgress = isCompanionWarmupInProgress
        self.tryAcquirePrefillLease = tryAcquirePrefillLease
        self.releasePrefillLease = releasePrefillLease
        self.deferColdPrefill = deferColdPrefill
        coordinator.registerEvictor(for: .localCleanup) { [weak self] in
            await self?.evictIfIdleForPeer() ?? false
        }
    }

    internal var hasInFlightLoadForTesting: Bool {
        inFlightLoad != nil
    }

    internal var hasInFlightMemoryWarningForTesting: Bool {
        inFlightLoad?.receivedMemoryWarning ?? false
    }

    /// Selects whether `LocalCleanupRuntime.init` should load `prefill` and whether `decode` and
    /// `prefill` should load concurrently:
    /// - When `deferColdPrefill` is enabled (keyboard extension) and `prefill` is not yet warmed,
    ///   load `decode` only so first-time setup finishes in ~18–20 s and live dictations never hit
    ///   an unexpected cold `prefill` compile before background warmup completes.
    /// - Once both `decode` and `prefill` are warmed on disk, load them in parallel (~1.8x faster).
    /// - Cold full compiles (`deferColdPrefill == false`) stay sequential to keep peak memory safe.
    nonisolated internal static func loadPlan(
        isColdCompile: Bool,
        isPrefillWarmed: Bool,
        deferColdPrefill: Bool
    ) -> LoadPlan {
        let shouldLoadPrefill = !deferColdPrefill || isPrefillWarmed
        let parallelMultiFunctionLoad = shouldLoadPrefill && !isColdCompile && isPrefillWarmed
        return LoadPlan(
            shouldLoadPrefill: shouldLoadPrefill,
            parallelMultiFunctionLoad: parallelMultiFunctionLoad
        )
    }

    /// True when every required Core ML function loaded successfully and can safely be marked
    /// warmed on disk. When `requirePrefill == false`, `decode` alone marks the runtime warmed.
    nonisolated internal static func shouldMarkRuntimeWarmed(
        declaredPrefillChunkLen: Int,
        supportsChunkedPrefill: Bool,
        requirePrefill: Bool = true
    ) -> Bool {
        !requirePrefill || declaredPrefillChunkLen <= 1 || supportsChunkedPrefill
    }

    /// True when a freshly loaded runtime is eligible to stay pinned in `cachedRuntime`.
    /// Never caches a `decode`-only runtime when `prefill` was required, so a transient `prefill`
    /// load glitch can never trap subsequent dictations in slow `S=1` token-by-token prefill.
    nonisolated internal static func shouldCacheLoadedRuntime(
        declaredPrefillChunkLen: Int,
        supportsChunkedPrefill: Bool,
        requirePrefill: Bool = true
    ) -> Bool {
        shouldMarkRuntimeWarmed(
            declaredPrefillChunkLen: declaredPrefillChunkLen,
            supportsChunkedPrefill: supportsChunkedPrefill,
            requirePrefill: requirePrefill
        )
    }

    /// True when a finished cold prewarm should retain the loaded runtime in RAM; if a memory
    /// warning fired mid-compile without a live cleanup waiter, release the in-RAM handle unless
    /// post-compile headroom recovered to `>= 56 MB` free within a `>= 131 MB` process limit.
    nonisolated internal static func shouldRetainColdPrewarmResult(
        receivedMemoryWarning: Bool,
        hasLiveCleanupRequest: Bool,
        postLoadSnapshot: CohereNanoModelStore.KeyboardMemorySnapshot,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        guard receivedMemoryWarning, !hasLiveCleanupRequest else { return true }
        return LocalCleanupModelStore.canRetainRuntimeAfterMemoryWarning(
            snapshot: postLoadSnapshot,
            allowUnconstrainedZeroTelemetry: allowUnconstrainedZeroTelemetry
        )
    }

    /// Eagerly evaluates any lingering `loading` flag from a prior process so `lastLoadWasInterrupted`
    /// is accurate before pre-load mode selection or `markCleanDismissal()`.
    nonisolated public func noteLaunchIfNeeded() {
        loadCoordination.withLock { state in
            guard !state.notedLaunch else { return }
            state.notedLaunch = true
            LocalCleanupModelStore.makeLoadGuard().noteLaunch()
        }
    }

    /// Marks an **actively running** Core ML load as cleanly dismissed so routine background OS
    /// reclamation isn't miscounted as a Jetsam OOM strike, without ever erasing an uncounted
    /// crash flag left over from a previous process.
    nonisolated public func markCleanDismissal() {
        loadCoordination.withLock { state in
            if !state.notedLaunch {
                state.notedLaunch = true
                LocalCleanupModelStore.makeLoadGuard().noteLaunch()
            }
            guard state.isLoading else { return }
            LocalCleanupModelStore.makeLoadGuard().markCleanDismissal()
        }
    }

    /// Re-arms the active load guard when the keyboard returns visible/active while a Core ML
    /// load is still running after a transient `markCleanDismissal()`.
    nonisolated public func rearmLoadGuardIfLoading() {
        loadCoordination.withLock { state in
            guard state.isLoading else { return }
            LocalCleanupModelStore.makeLoadGuard().beginLoad()
        }
    }

    /// Pre-loads and compiles the Neural Engine E5RT shader cache inside the active process
    /// sandbox so the user's first dictation completes in sub-second latency.
    public func prewarm(
        installed: LocalCleanupModelStore.Installed? = nil,
        shouldAbortBeforeLoad: (@Sendable () -> Bool)? = nil,
        beforeLoad: (@Sendable () async -> Void)? = nil
    ) async throws {
        evictionTask?.cancel()
        evictionTask = nil
        defer {
            if cachedRuntime != nil && activeCleanCount == 0 {
                scheduleEviction()
            }
        }
        try Task.checkCancellation()
        _ = try await ensureLoaded(
            installed: installed,
            beforeLoad: beforeLoad,
            shouldAbortBeforeLoad: shouldAbortBeforeLoad,
            isLiveCleanupRequest: false,
            allowPeerEviction: true
        )
    }

    /// Speculatively pre-loads an already-warmed (`isKeyboardRuntimeWarmed == true`) Clear Local
    /// runtime in the background (for example while the user is speaking) ONLY when live keyboard
    /// memory headroom supports co-residency (`>= 56 MiB` free).
    ///
    /// Invariants:
    /// - Never runs a cold E5RT compile.
    /// - Never evicts Cohere Nano or other peers (`allowPeerEviction == false`).
    /// - Queues cleanly behind any in-flight Cohere Nano load via `coordinator.withSerializedLoad`.
    /// - If a live `clean(...)` call arrives while this prewarm is in flight, it seamlessly joins
    ///   the in-flight load and upgrades `allowPrewarmAbort = false` / `allowPeerEviction = true`.
    @discardableResult
    public func prewarmWarmIfCoResident(
        installed: LocalCleanupModelStore.Installed? = nil,
        shouldAbortBeforeLoad: (@Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard let resolvedInstalled = try? resolveInstalled(installed) else {
            return false
        }
        if cachedRuntime != nil, cachedInstalled == resolvedInstalled {
            return true
        }
        guard activeCleanCount == 0 else {
            return false
        }
        let requiresPrefillWarmup = !deferColdPrefill
            && LocalCleanupModelStore.metadataDeclaresPrefillChunk(at: resolvedInstalled.metadata)
        guard isRuntimeWarmed(resolvedInstalled.marker),
              !requiresPrefillWarmup || isPrefillWarmed(resolvedInstalled.marker) else {
            return false
        }
        guard LocalCleanupModelStore.allowsKeyboardWarmCoResidentLoad() else {
            return false
        }
        evictionTask?.cancel()
        evictionTask = nil
        defer {
            if cachedRuntime != nil && activeCleanCount == 0 {
                scheduleEviction()
            }
        }
        do {
            try Task.checkCancellation()
            _ = try await ensureLoaded(
                installed: resolvedInstalled,
                beforeLoad: nil,
                shouldAbortBeforeLoad: shouldAbortBeforeLoad,
                isLiveCleanupRequest: false,
                allowPeerEviction: false
            )
            return true
        } catch {
            return false
        }
    }

    /// Compiles Clear Local's multi-token `prefill` function lazily in the background once `decode`
    /// is already warmed and the keyboard is idle with comfortable headroom.
    ///
    /// Invariants:
    /// - Never acquires `coordinator.withSerializedLoad` so live Cohere Nano reloads and
    ///   `decode`-only Clear Local dictations never stall behind the ~18–20 s `prefill` compile.
    /// - Never arms `LoadGuard`, so a background compile can never trigger a crash-guard lockout
    ///   of a working `decode`-only installation.
    /// - Once compiled, marks `prefill` warmed on disk and atomically attaches `prefillModel` to
    ///   the resident `cachedRuntime` (if still current and healthy); otherwise releases the
    ///   in-RAM handle off-actor while preserving the on-disk E5RT cache for future warm reloads.
    @discardableResult
    public func prewarmPrefillInBackgroundIfNeeded(
        installed: LocalCleanupModelStore.Installed? = nil,
        shouldAbortBeforeLoad: (@Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard let resolvedInstalled = try? resolveInstalled(installed) else {
            return false
        }
        if let active = backgroundPrefillFlight {
            if active.installed == resolvedInstalled {
                return await (active.task?.value ?? false)
            }
            active.cancelled.withLock { $0 = true }
            active.task?.cancel()
            backgroundPrefillFlight = nil
        }
        guard LocalCleanupModelStore.isKeyboardEligible(),
              !LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: resolvedInstalled.marker),
              isRuntimeWarmed(resolvedInstalled.marker),
              !isPrefillWarmed(resolvedInstalled.marker),
              LocalCleanupModelStore.metadataDeclaresPrefillChunk(at: resolvedInstalled.metadata),
              activeCleanCount == 0,
              inFlightLoad == nil,
              !coordinator.isLoadInFlight,
              !isCompanionWarmupInProgress(),
              LocalCleanupModelStore.allowsKeyboardBackgroundPrefillCompile(),
              shouldAbortBeforeLoad?() != true else {
            return false
        }
        noteLaunchIfNeeded()
        guard !LocalCleanupModelStore.makeLoadGuard().lastLoadWasInterrupted else {
            return false
        }

        let flightID = UUID()
        let startEpoch = evictionEpoch
        let flight = BackgroundPrefillFlight(
            id: flightID,
            installed: resolvedInstalled,
            startEpoch: startEpoch
        )
        let cancelledGate = flight.cancelled
        let memoryWarningGate = flight.receivedMemoryWarning
        let markPrefill = markPrefillWarmed
        let setPrefillActive = setPrefillWarmupInProgress
        let isCompanionActive = isCompanionWarmupInProgress
        let acquireLease = tryAcquirePrefillLease
        let releaseLease = releasePrefillLease
        let usesDefaultStoreDirectory = resolvedInstalled.directory.standardizedFileURL
            == LocalCleanupModelStore.directory.standardizedFileURL
        backgroundPrefillFlight = flight

        let task = Task.detached(priority: .utility) { [weak self] () async -> Bool in
            defer {
                Task { [weak self] in
                    await self?.clearBackgroundPrefillFlightIfCurrent(id: flightID)
                }
            }
            guard !Task.isCancelled,
                  !cancelledGate.withLock({ $0 }),
                  !isCompanionActive(),
                  shouldAbortBeforeLoad?() != true,
                  LocalCleanupModelStore.allowsKeyboardBackgroundPrefillCompile() else {
                return false
            }
            let architecture: LocalCleanupRuntime.ArchitectureConfig
            if let metaData = try? Data(contentsOf: resolvedInstalled.metadata),
               let parsed = try? LocalCleanupRuntime.ArchitectureConfig.parse(from: metaData) {
                architecture = parsed
            } else {
                return false
            }
            guard architecture.prefillChunkLen > 1 else {
                return false
            }
            let expectedSliding = architecture.hasSlidingAttentionHint
                ?? (resolvedInstalled.ropeCosSliding != nil && architecture.modelType != "lfm2")

            var modelBox: UncheckedModelBox? = await withCheckedContinuation { continuation in
                Self.backgroundPrefillQueue.async {
                    guard !cancelledGate.withLock({ $0 }),
                          !isCompanionActive(),
                          shouldAbortBeforeLoad?() != true,
                          let leaseToken = acquireLease() else {
                        continuation.resume(returning: nil)
                        return
                    }
                    setPrefillActive(true)
                    defer {
                        setPrefillActive(false)
                        releaseLease(leaseToken)
                    }
                    let loaded: UncheckedModelBox? = autoreleasepool {
                        guard let candidate = LocalCleanupRuntime.loadPrefillModel(at: resolvedInstalled.model),
                              LocalCleanupRuntime.validatePrefillModel(
                                  candidate,
                                  declaredPrefillChunk: architecture.prefillChunkLen,
                                  architecture: architecture,
                                  hasSlidingAttention: expectedSliding
                              ) else {
                            return nil
                        }
                        return UncheckedModelBox(candidate)
                    }
                    continuation.resume(returning: loaded)
                }
            }
            guard modelBox != nil else {
                return false
            }
            // Verify the model was not removed, replaced, or marked unsupported while compiling.
            let stillInstalled: Bool = if usesDefaultStoreDirectory {
                LocalCleanupModelStore.installed()?.marker == resolvedInstalled.marker
            } else {
                FileManager.default.fileExists(atPath: resolvedInstalled.model.path)
            }
            guard stillInstalled,
                  !LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: resolvedInstalled.marker) else {
                autoreleasepool { modelBox = nil }
                return false
            }

            markPrefill(resolvedInstalled.marker)

            if let box = modelBox {
                _ = await self?.completeBackgroundPrefill(
                    flightID: flightID,
                    installed: resolvedInstalled,
                    startEpoch: startEpoch,
                    receivedMemoryWarning: memoryWarningGate.withLock { $0 },
                    cancelled: cancelledGate.withLock { $0 },
                    modelBox: box
                )
            }
            // Release our local reference off-actor (if not attached to `cachedRuntime`, the
            // MLModel deallocates here on the `.utility` thread while keeping the E5RT disk cache).
            autoreleasepool { modelBox = nil }
            return true
        }
        flight.task = task
        return await task.value
    }

    private func completeBackgroundPrefill(
        flightID: UUID,
        installed: LocalCleanupModelStore.Installed,
        startEpoch: UInt64,
        receivedMemoryWarning: Bool,
        cancelled: Bool,
        modelBox: UncheckedModelBox
    ) -> Bool {
        if backgroundPrefillFlight?.id == flightID {
            backgroundPrefillFlight = nil
        }
        guard !receivedMemoryWarning,
              !cancelled,
              evictionEpoch == startEpoch,
              let runtime = cachedRuntime,
              cachedInstalled == installed,
              LocalCleanupModelStore.allowsKeyboardCleanup() else {
            return false
        }
        return runtime.attachPrefillModel(modelBox.model)
    }

    private func clearBackgroundPrefillFlightIfCurrent(id flightID: UUID) {
        if backgroundPrefillFlight?.id == flightID {
            backgroundPrefillFlight = nil
        }
    }

    public func clean(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        installed: LocalCleanupModelStore.Installed? = nil,
        beforeLoad: (@Sendable () async -> Void)? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil,
        onModelLoadStateChanged: (@Sendable (Bool) -> Void)? = nil
    ) async throws -> String {
        try await cleanWithMetrics(
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            installed: installed,
            beforeLoad: beforeLoad,
            onPartialText: onPartialText,
            onModelLoadStateChanged: onModelLoadStateChanged
        ).text
    }

    public func cleanWithMetrics(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        installed: LocalCleanupModelStore.Installed? = nil,
        beforeLoad: (@Sendable () async -> Void)? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil,
        onModelLoadStateChanged: (@Sendable (Bool) -> Void)? = nil
    ) async throws -> CleanOutput {
        evictionTask?.cancel()
        evictionTask = nil
        activeCleanCount += 1
        coordinator.beginInference(for: .localCleanup)
        defer {
            activeCleanCount = max(0, activeCleanCount - 1)
            coordinator.endInference(for: .localCleanup)
            if cachedRuntime != nil && activeCleanCount == 0 {
                scheduleEviction()
            }
        }
        try Task.checkCancellation()

        let resolvedInstalled = try resolveInstalled(installed)
        let runtime: LocalCleanupRuntime
        let cacheHit: Bool
        let loadMs: Int
        let loadTelemetry: LoadTelemetry
        if let existing = cachedRuntime, cachedInstalled == resolvedInstalled {
            runtime = existing
            cacheHit = true
            loadMs = 0
            let hitMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
            loadTelemetry = LoadTelemetry(
                attempts: 0,
                evictedPeerBeforeLoad: false,
                retriedAfterPeerEviction: false,
                preLoadAvailableMB: Self.telemetryMiB(hitMem.available, valid: hitMem.hasTaskVMInfo || hitMem.available > 0),
                postLoadAvailableMB: nil,
                postLoadNeuralMB: Self.telemetryMiB(hitMem.neural, valid: hitMem.hasTaskVMInfo)
            )
        } else {
            let loadStart = ContinuousClock.now
            let loaded = try await ensureLoaded(
                installed: resolvedInstalled,
                beforeLoad: beforeLoad,
                onLoadingChanged: onModelLoadStateChanged,
                isLiveCleanupRequest: true,
                allowPeerEviction: true
            )
            guard let loadedRuntime = loaded.runtime else {
                throw LocalCleanupRuntimeError.lowMemoryHeadroom
            }
            runtime = loadedRuntime
            cacheHit = false
            loadMs = Self.elapsedMilliseconds(since: loadStart)
            loadTelemetry = loaded.telemetry
        }

        // Unified post-lookup headroom check (covering both cached and freshly-loaded runtimes):
        // if below v4.2's 32 MiB cleanup floor, reclaim idle peers before falling back.
        var runMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        if !LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: runMem) {
            await beforeLoad?()
            _ = await coordinator.evictIdlePeers(excluding: .localCleanup)
            try Task.checkCancellation()
            runMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
            guard LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: runMem) else {
                evictNow()
                throw LocalCleanupRuntimeError.lowMemoryHeadroom
            }
        }

        // Run inference off-actor (chained to keep single-caller safety on `runtime`) so actor
        // control methods like `evictNow()` and `evictIfOwnerMatches()` never block behind clean().
        let priorWork = lastCleanWorkTask
        let work = Task.detached(priority: .userInitiated) { () async throws -> (text: String, inferMs: Int, telemetry: LocalCleanupRuntime.InferenceTelemetry) in
            var activeRuntime: LocalCleanupRuntime? = runtime
            defer {
                autoreleasepool { activeRuntime = nil }
            }
            await priorWork?.value
            try Task.checkCancellation()
            let execMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
            guard LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: execMem) else {
                throw LocalCleanupRuntimeError.lowMemoryHeadroom
            }
            guard let runner = activeRuntime else {
                throw LocalCleanupRuntimeError.lowMemoryHeadroom
            }
            let inferStart = ContinuousClock.now
            let result = try runner.cleanWithTelemetry(
                rawTranscript: rawTranscript,
                config: config,
                cursorContext: cursorContext,
                onPartialText: onPartialText
            )
            return (result.text, Self.elapsedMilliseconds(since: inferStart), result.telemetry)
        }
        lastCleanWorkTask = Task { _ = try? await work.value }
        let inferResult = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        let metrics = LocalCleanupMetrics(
            loadMs: loadMs,
            inferMs: inferResult.inferMs,
            cacheHit: cacheHit,
            loadAttempts: loadTelemetry.attempts,
            evictedPeerBeforeLoad: loadTelemetry.evictedPeerBeforeLoad,
            retriedAfterPeerEviction: loadTelemetry.retriedAfterPeerEviction,
            preLoadAvailableMB: loadTelemetry.preLoadAvailableMB,
            postLoadAvailableMB: loadTelemetry.postLoadAvailableMB,
            postLoadNeuralMB: loadTelemetry.postLoadNeuralMB,
            usedChunkedPrefill: inferResult.telemetry.usedChunkedPrefill,
            prefillMs: inferResult.telemetry.prefillMs,
            decodeMs: inferResult.telemetry.decodeMs,
            promptTokens: inferResult.telemetry.promptTokens,
            outputTokens: inferResult.telemetry.outputTokens,
            chunkCount: inferResult.telemetry.chunkCount
        )
        return CleanOutput(text: inferResult.text, metrics: metrics)
    }

    nonisolated private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: ContinuousClock.now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds) / 1e18
        return max(0, Int(((seconds + attoseconds) * 1000).rounded()))
    }

    nonisolated private static func telemetryMiB(_ bytes: UInt64, valid: Bool) -> Int? {
        guard valid else { return nil }
        return Int(bytes >> 20)
    }

    private func resolveInstalled(
        _ installed: LocalCleanupModelStore.Installed?
    ) throws -> LocalCleanupModelStore.Installed {
        if let installed {
            return installed
        }
        if let defaultInstalled = LocalCleanupModelStore.installed() {
            return defaultInstalled
        }
        throw LocalCleanupRuntimeError.modelNotInstalled
    }

    private func ensureLoaded(
        installed: LocalCleanupModelStore.Installed?,
        beforeLoad: (@Sendable () async -> Void)? = nil,
        onLoadingChanged: (@Sendable (Bool) -> Void)? = nil,
        shouldAbortBeforeLoad: (@Sendable () -> Bool)? = nil,
        isLiveCleanupRequest: Bool = false,
        allowPeerEviction: Bool = true
    ) async throws -> LoadResultValue {
        let resolvedInstalled = try resolveInstalled(installed)

        // If an earlier live cleanup used an ephemeral (uncached) runtime that is still executing,
        // wait for it to finish and release its weights before loading another runtime from any
        // entry point (`cleanWithMetrics`, `prewarm`, or `prewarmWarmIfCoResident`).
        if cachedRuntime == nil, let inflightWork = lastCleanWorkTask {
            await inflightWork.value
            try Task.checkCancellation()
        }

        if let existing = cachedRuntime, cachedInstalled == resolvedInstalled {
            let allRequiredLoaded = Self.shouldMarkRuntimeWarmed(
                declaredPrefillChunkLen: existing.architecture.prefillChunkLen,
                supportsChunkedPrefill: existing.supportsChunkedPrefill,
                requirePrefill: !deferColdPrefill
            )
            if allRequiredLoaded {
                // Heal purged Library/Caches warmup markers when the full runtime is already resident.
                if !isRuntimeWarmed(resolvedInstalled.marker) {
                    markRuntimeWarmed(resolvedInstalled.marker)
                }
                if existing.supportsChunkedPrefill && !isPrefillWarmed(resolvedInstalled.marker) {
                    markPrefillWarmed(resolvedInstalled.marker)
                }
                return LoadResultValue(runtime: existing, telemetry: LoadTelemetry())
            }
            cachedRuntime = nil
            cachedInstalled = nil
            coordinator.setResident(false, for: .localCleanup)
            Task.detached(priority: .utility) { _ = existing }
        }
        if let old = cachedRuntime {
            // Evict a superseded model version BEFORE measuring memory headroom or loading the replacement.
            cachedRuntime = nil
            cachedInstalled = nil
            coordinator.setResident(false, for: .localCleanup)
            Task.detached(priority: .utility) { _ = old }
        }

        if let active = inFlightLoad {
            if active.installed == resolvedInstalled && active.epoch == evictionEpoch {
                if isLiveCleanupRequest {
                    // A live dictation joined an in-flight prewarm: never let keyboard-dismissal
                    // prewarm abort cancel a live dictation's cleanup load, and allow peer eviction.
                    active.hasLiveCleanupRequest.withLock { $0 = true }
                    active.allowPrewarmAbort.withLock { $0 = false }
                    active.allowPeerEviction.withLock { $0 = true }
                }
                do {
                    return try await awaitInFlightLoad(active)
                } catch is CancellationError where isLiveCleanupRequest && !Task.isCancelled && active.startedAsWarmSpeculativePrewarm {
                    // The joined speculative prewarm aborted on its own (e.g. tight co-residency
                    // check just before we joined). Fall through to perform a live load.
                    if let existing = cachedRuntime, cachedInstalled == resolvedInstalled {
                        return LoadResultValue(runtime: existing, telemetry: LoadTelemetry())
                    }
                }
            } else {
                // Cancel and fail any superseded version's in-flight load cleanly before replacing it.
                evictionEpoch &+= 1
                inFlightLoad = nil
                active.task?.cancel()
                failWaiters(of: active, with: LocalCleanupRuntimeError.lowMemoryHeadroom)
            }
        }

        guard LocalCleanupModelStore.isKeyboardEligible() else {
            throw LocalCleanupRuntimeError.hardwareUnsupported
        }
        guard !LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: resolvedInstalled.marker) else {
            throw LocalCleanupRuntimeError.neuralEngineUnavailable
        }
        noteLaunchIfNeeded()
        let loadGuard = LocalCleanupModelStore.makeLoadGuard()
        guard !loadGuard.lastLoadWasInterrupted else {
            throw LocalCleanupRuntimeError.keyboardLoadPaused
        }

        let requiresPrefillWarmup = !deferColdPrefill
            && LocalCleanupModelStore.metadataDeclaresPrefillChunk(at: resolvedInstalled.metadata)
        let prefillAlreadyWarmed = isPrefillWarmed(resolvedInstalled.marker)
        let isColdCompile = !isRuntimeWarmed(resolvedInstalled.marker)
            || (requiresPrefillWarmup && !prefillAlreadyWarmed)
        let plan = Self.loadPlan(
            isColdCompile: isColdCompile,
            isPrefillWarmed: prefillAlreadyWarmed,
            deferColdPrefill: deferColdPrefill
        )
        let markRuntime = markRuntimeWarmed
        let markPrefill = markPrefillWarmed
        let isCompanionActive = isCompanionWarmupInProgress
        let acquireColdLease = tryAcquirePrefillLease
        let releaseColdLease = releasePrefillLease
        if !allowPeerEviction && isColdCompile {
            throw CancellationError()
        }

        // Run caller-provided pre-load eviction hook BEFORE acquiring the FIFO load lock so an
        // arbitrary callback can never deadlock `withSerializedLoad`.
        let initialMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        var evictedPeerUpfront = false
        if allowPeerEviction,
           let beforeLoad,
           LocalCleanupModelStore.shouldEvictPeerBeforeLoad(
               isColdCompile: isColdCompile,
               snapshot: initialMem
           ) {
            evictedPeerUpfront = true
            await beforeLoad()
            try Task.checkCancellation()
            if let existing = cachedRuntime, cachedInstalled == resolvedInstalled {
                return LoadResultValue(runtime: existing, telemetry: LoadTelemetry())
            }
            if let active = inFlightLoad, active.installed == resolvedInstalled, active.epoch == evictionEpoch {
                if isLiveCleanupRequest {
                    active.hasLiveCleanupRequest.withLock { $0 = true }
                    active.allowPrewarmAbort.withLock { $0 = false }
                    active.allowPeerEviction.withLock { $0 = true }
                }
                do {
                    return try await awaitInFlightLoad(active)
                } catch is CancellationError where isLiveCleanupRequest && !Task.isCancelled && active.startedAsWarmSpeculativePrewarm {
                    if let existing = cachedRuntime, cachedInstalled == resolvedInstalled {
                        return LoadResultValue(runtime: existing, telemetry: LoadTelemetry())
                    }
                }
            }
        }

        let startEpoch = evictionEpoch
        let loadID = UUID()
        let coordinatorRef = coordinator
        let loadLock = loadCoordination
        let isColdPrewarm = !isLiveCleanupRequest && isColdCompile
        let flight = InFlightLoad(
            id: loadID,
            installed: resolvedInstalled,
            epoch: startEpoch,
            isColdPrewarm: isColdPrewarm,
            startedAsWarmSpeculativePrewarm: !isLiveCleanupRequest && !allowPeerEviction,
            hasLiveCleanupRequest: isLiveCleanupRequest,
            allowPrewarmAbort: !isLiveCleanupRequest && shouldAbortBeforeLoad != nil,
            allowPeerEviction: allowPeerEviction
        )
        let liveCleanupGate = flight.hasLiveCleanupRequest
        let abortGate = flight.allowPrewarmAbort
        let evictionGate = flight.allowPeerEviction
        let initialPreLoadAvailMB = Self.telemetryMiB(
            initialMem.available,
            valid: initialMem.hasTaskVMInfo || initialMem.available > 0
        )
        let didEvictUpfront = evictedPeerUpfront
        inFlightLoad = flight

        let loadTask = Task.detached(priority: .userInitiated) { [weak self] () async in
            do {
                let loaded = try await coordinatorRef.withSerializedLoad { [weak self] () async throws -> LoadResultValue in
                    try Task.checkCancellation()
                    guard !(abortGate.withLock { $0 } && shouldAbortBeforeLoad?() == true) else {
                        throw CancellationError()
                    }

                    var telemetry = LoadTelemetry(
                        attempts: 0,
                        evictedPeerBeforeLoad: didEvictUpfront,
                        retriedAfterPeerEviction: false,
                        preLoadAvailableMB: initialPreLoadAvailMB,
                        postLoadAvailableMB: nil,
                        postLoadNeuralMB: nil
                    )

                    var preMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    if telemetry.preLoadAvailableMB == nil {
                        telemetry.preLoadAvailableMB = Self.telemetryMiB(
                            preMem.available,
                            valid: preMem.hasTaskVMInfo || preMem.available > 0
                        )
                    }
                    let canEvictPeers = evictionGate.withLock { $0 }
                    if !canEvictPeers {
                        guard LocalCleanupModelStore.allowsKeyboardWarmCoResidentLoad(snapshot: preMem) else {
                            throw CancellationError()
                        }
                    } else if LocalCleanupModelStore.shouldEvictPeerBeforeLoad(
                        isColdCompile: isColdCompile,
                        snapshot: preMem
                    ) {
                        if await coordinatorRef.evictIdlePeers(excluding: .localCleanup) {
                            telemetry.evictedPeerBeforeLoad = true
                        }
                        try Task.checkCancellation()
                        guard !(abortGate.withLock { $0 } && shouldAbortBeforeLoad?() == true) else {
                            throw CancellationError()
                        }
                        preMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    }

                    guard LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: preMem) else {
                        loadGuard.recordDiagnostic(
                            "Low headroom (\(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)"
                        )
                        throw LocalCleanupRuntimeError.lowMemoryHeadroom
                    }

                    let isolatedFloor = LocalCleanupModelStore.isolatedNeuralFloor(for: resolvedInstalled)
                    let coResidentFloor = LocalCleanupModelStore.coResidentNeuralFloor(isolatedFloor: isolatedFloor)

                    enum AttemptOutcome {
                        case ready(LocalCleanupRuntime, CohereNanoModelStore.KeyboardMemorySnapshot, allowCaching: Bool)
                        case runComputePlan
                        case retryAfterPeerEviction(neuralBeforeEvict: UInt64)
                    }

                    var ranComputePlan = false
                    var evictedPeer = false
                    for attempt in 1...3 {
                        telemetry.attempts = attempt
                        // Serialize cold ANE compilation against any companion-app pronunciation
                        // compile holding the cross-process lease so `ANECompilerService` never
                        // runs two heavy compiles simultaneously.
                        var coldLeaseToken: OnDeviceANECompileLease.Token?
                        if isColdCompile {
                            let deadline = ContinuousClock.now + .seconds(35)
                            while true {
                                try Task.checkCancellation()
                                guard !(abortGate.withLock { $0 } && shouldAbortBeforeLoad?() == true) else {
                                    throw CancellationError()
                                }
                                if !isCompanionActive(), let token = acquireColdLease() {
                                    coldLeaseToken = token
                                    break
                                }
                                if ContinuousClock.now >= deadline {
                                    loadGuard.recordDiagnostic("Deferred cold compile while companion holds ANE lease")
                                    throw LocalCleanupRuntimeError.compileLeaseBusy
                                }
                                try await Task.sleep(for: .milliseconds(250))
                            }
                        }
                        defer {
                            if let token = coldLeaseToken {
                                releaseColdLease(token)
                                coldLeaseToken = nil
                            }
                        }
                        let outcome: AttemptOutcome = try autoreleasepool {
                            // Atomically verify dismissal has not intervened before arming `beginLoad()` so
                            // `handleDisappear()` can never interleave `markCleanDismissal()` ahead of `beginLoad()`.
                            let attemptPre = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                            coordinatorRef.recordNeuralLedgerObservation(
                                attemptPre.neural,
                                hasTaskVMInfo: attemptPre.hasTaskVMInfo
                            )
                            // Revalidate headroom right before arming LoadGuard so a cold prewarm
                            // that waited on the compile lease or survived a memory warning never
                            // starts compiling below the keyboard Jetsam floor.
                            guard LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: attemptPre) else {
                                loadGuard.recordDiagnostic(
                                    "Low headroom (\(attemptPre.available >> 20) MB free / \(attemptPre.limit >> 20) MB limit)"
                                )
                                throw LocalCleanupRuntimeError.lowMemoryHeadroom
                            }
                            let armed = loadLock.withLock { state -> Bool in
                                if (abortGate.withLock { $0 } && shouldAbortBeforeLoad?() == true) || Task.isCancelled {
                                    return false
                                }
                                loadGuard.recordDiagnostic(
                                    "Loading (\(attemptPre.footprint >> 20) MB used, \(attemptPre.available >> 20) MB free / \(attemptPre.limit >> 20) MB limit)"
                                )
                                loadGuard.beginLoad()
                                state.isLoading = true
                                return true
                            }
                            guard armed else {
                                throw CancellationError()
                            }
                            var succeeded = false
                            onLoadingChanged?(true)
                            defer {
                                let didSucceed = succeeded
                                onLoadingChanged?(false)
                                loadLock.withLock { state in
                                    state.isLoading = false
                                    loadGuard.finishLoad(succeeded: didSucceed)
                                }
                            }

                            var loaded: LocalCleanupRuntime? = try LocalCleanupRuntime(
                                installed: resolvedInstalled,
                                loadPrefill: plan.shouldLoadPrefill,
                                parallelMultiFunctionLoad: plan.parallelMultiFunctionLoad
                            )
                            let postMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                            coordinatorRef.recordNeuralLedgerObservation(
                                postMem.neural,
                                hasTaskVMInfo: postMem.hasTaskVMInfo
                            )

                            let peerStatus = coordinatorRef.peerStatus(excluding: .localCleanup)
                            let planVerified = LocalCleanupModelStore.isANEPlanVerified(for: resolvedInstalled.marker)
                            let runtimeVerified = LocalCleanupModelStore.isANERuntimeVerified(for: resolvedInstalled.marker)
                            let observedNonZero = coordinatorRef.hasObservedNonZeroNeuralLedger()
                            let canMutatePeers = evictionGate.withLock { $0 }
                            let allowPlanProbe = !ranComputePlan && canMutatePeers
                            let decision = NeuralEnginePlacementVerifier.evaluate(
                                model: .localCleanup,
                                before: attemptPre,
                                after: postMem,
                                minDelta: LocalCleanupModelStore.minimumNeuralEngineLedgerDelta,
                                isolatedFloor: isolatedFloor,
                                coResidentFloor: coResidentFloor,
                                peerResident: peerStatus.resident,
                                peerIsIdle: peerStatus.allIdle,
                                peerRecentlyEvicted: evictedPeer,
                                hasTrustedPlan: planVerified,
                                hasRuntimeVerification: runtimeVerified,
                                observedNonZeroLedgerOnOS: observedNonZero,
                                allowOnDemandComputePlan: allowPlanProbe
                            )

                            switch decision {
                            case .accepted(let source):
                                if source == .ledgerDelta {
                                    LocalCleanupModelStore.markANERuntimeVerified(for: resolvedInstalled.marker)
                                }
                                guard let loadedRuntime = loaded else {
                                    throw LocalCleanupRuntimeError.verificationInconclusive
                                }
                                let allRequiredFunctionsLoaded = Self.shouldMarkRuntimeWarmed(
                                    declaredPrefillChunkLen: loadedRuntime.architecture.prefillChunkLen,
                                    supportsChunkedPrefill: loadedRuntime.supportsChunkedPrefill,
                                    requirePrefill: plan.shouldLoadPrefill
                                )
                                let hasLiveCleanup = liveCleanupGate.withLock { $0 }
                                if !hasLiveCleanup && !allRequiredFunctionsLoaded {
                                    loaded = nil
                                    if isColdPrewarm {
                                        loadGuard.recordFailureDiagnostic(
                                            "Prefill function unavailable during cold warmup (footprint=\(postMem.footprint >> 20) MB, avail=\(postMem.available >> 20) MB)"
                                        )
                                        throw LocalCleanupRuntimeError.prefillUnavailable
                                    }
                                    // Never commit a degraded decode-only runtime from a warm or
                                    // speculative prewarm: abort cleanly so live dictation loads full prefill.
                                    throw CancellationError()
                                }
                                let allowCaching = Self.shouldCacheLoadedRuntime(
                                    declaredPrefillChunkLen: loadedRuntime.architecture.prefillChunkLen,
                                    supportsChunkedPrefill: loadedRuntime.supportsChunkedPrefill,
                                    requirePrefill: plan.shouldLoadPrefill
                                )
                                succeeded = true
                                if allRequiredFunctionsLoaded {
                                    markRuntime(resolvedInstalled.marker)
                                }
                                if loadedRuntime.supportsChunkedPrefill {
                                    markPrefill(resolvedInstalled.marker)
                                }
                                loadGuard.recordDiagnostic(
                                    "Ready (\(postMem.footprint >> 20) MB used, \(postMem.available >> 20) MB free, \(postMem.neural >> 20) MB ANE\(allowCaching ? "" : ", prefill missing"))"
                                )
                                try Task.checkCancellation()
                                return .ready(loadedRuntime, postMem, allowCaching: allowCaching)

                            case .needsComputePlan where allowPlanProbe:
                                // Release runtime weights before inspecting MLComputePlan; LoadGuard unwinds on scope exit.
                                loaded = nil
                                return .runComputePlan

                            case .needsPeerEvictionRetry where !evictedPeer && canMutatePeers:
                                loaded = nil
                                return .retryAfterPeerEviction(neuralBeforeEvict: attemptPre.neural)

                            case .needsPeerEvictionRetry where !canMutatePeers,
                                 .needsComputePlan where !canMutatePeers:
                                // Speculative co-resident prewarm never evicts Cohere Nano or runs cold compute-plan probes.
                                loaded = nil
                                throw CancellationError()

                            case .inconclusive(let reason):
                                loaded = nil
                                let delta = OnDeviceModelCoordinator.formatSignedDeltaMiB(
                                    before: attemptPre.neural,
                                    after: postMem.neural
                                )
                                loadGuard.recordFailureDiagnostic(
                                    "ANE inconclusive (\(reason.rawValue), attempt=\(attempt), pre=\(attemptPre.neural >> 20) MB, post=\(postMem.neural >> 20) MB, delta=\(delta) MB, footprint=\(postMem.footprint >> 20) MB, avail=\(postMem.available >> 20) MB, peer=\(peerStatus.resident ? "resident" : "none"), plan=\(planVerified), rt=\(runtimeVerified))"
                                )
                                throw LocalCleanupRuntimeError.verificationInconclusive

                            case .needsPeerEvictionRetry, .needsComputePlan:
                                loaded = nil
                                let delta = OnDeviceModelCoordinator.formatSignedDeltaMiB(
                                    before: attemptPre.neural,
                                    after: postMem.neural
                                )
                                loadGuard.recordFailureDiagnostic(
                                    "ANE inconclusive (exhausted, attempt=\(attempt), pre=\(attemptPre.neural >> 20) MB, post=\(postMem.neural >> 20) MB, delta=\(delta) MB, footprint=\(postMem.footprint >> 20) MB, avail=\(postMem.available >> 20) MB, peer=\(peerStatus.resident ? "resident" : "none"), plan=\(planVerified), rt=\(runtimeVerified))"
                                )
                                throw LocalCleanupRuntimeError.verificationInconclusive
                            }
                        }

                        if let token = coldLeaseToken {
                            releaseColdLease(token)
                            coldLeaseToken = nil
                        }
                        switch outcome {
                        case .ready(let readyRuntime, let postMem, let allowCaching):
                            // Commit cachedRuntime + setResident(true) atomically on the actor BEFORE
                            // releasing `withSerializedLoad`, eliminating any handoff/phantom-residency gap.
                            guard let self else {
                                throw CancellationError()
                            }
                            let commitOutcome = await self.commitLoadedRuntimeIfCurrent(
                                readyRuntime,
                                installed: resolvedInstalled,
                                loadID: loadID,
                                startEpoch: startEpoch,
                                postLoadSnapshot: postMem,
                                allowCaching: allowCaching
                            )
                            telemetry.postLoadAvailableMB = Self.telemetryMiB(
                                postMem.available,
                                valid: postMem.hasTaskVMInfo || postMem.available > 0
                            )
                            telemetry.postLoadNeuralMB = Self.telemetryMiB(
                                postMem.neural,
                                valid: postMem.hasTaskVMInfo
                            )
                            switch commitOutcome {
                            case .committed, .ephemeralNotCached:
                                return LoadResultValue(runtime: readyRuntime, telemetry: telemetry)
                            case .warmedOnDiskReleased:
                                // On-disk E5RT cache + warmup marker succeeded, but a memory warning
                                // fired mid-compile and headroom stayed tight: let `readyRuntime`
                                // deallocate here off-actor before `withSerializedLoad` unlocks.
                                return LoadResultValue(runtime: nil, telemetry: telemetry)
                            case .evicted:
                                throw LocalCleanupRuntimeError.lowMemoryHeadroom
                            }

                        case .runComputePlan:
                            ranComputePlan = true
                            try Task.checkCancellation()
                            guard !(abortGate.withLock { $0 } && shouldAbortBeforeLoad?() == true) else {
                                throw CancellationError()
                            }
                            let expectsPrefill = plan.shouldLoadPrefill
                                && LocalCleanupModelStore.metadataDeclaresPrefillChunk(at: resolvedInstalled.metadata)
                            switch await NeuralEngineComputePlanInspector.verifyLocalCleanupModel(
                                at: resolvedInstalled.model,
                                expectsPrefill: expectsPrefill
                            ) {
                            case .supported:
                                LocalCleanupModelStore.markANEPlanVerified(for: resolvedInstalled.marker)
                            case .unsupported(let detail):
                                LocalCleanupModelStore.markANEPlanUnsupported(for: resolvedInstalled.marker)
                                loadGuard.recordFailureDiagnostic("Unsupported on Neural Engine (\(detail))")
                                throw LocalCleanupRuntimeError.neuralEngineUnavailable
                            case .inconclusive(let detail):
                                loadGuard.recordFailureDiagnostic("Compute plan inconclusive (\(detail))")
                                throw LocalCleanupRuntimeError.verificationInconclusive
                            }
                            try Task.checkCancellation()
                            guard !(abortGate.withLock { $0 } && shouldAbortBeforeLoad?() == true) else {
                                throw CancellationError()
                            }
                            let retryMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                            guard LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: retryMem) else {
                                loadGuard.recordDiagnostic(
                                    "Low headroom (\(retryMem.available >> 20) MB free / \(retryMem.limit >> 20) MB limit)"
                                )
                                throw LocalCleanupRuntimeError.lowMemoryHeadroom
                            }

                        case .retryAfterPeerEviction(let neuralBeforeEvict):
                            evictedPeer = true
                            telemetry.retriedAfterPeerEviction = true
                            _ = await coordinatorRef.evictIdlePeers(excluding: .localCleanup)
                            await OnDeviceModelCoordinator.waitForNeuralDrain(
                                targetFloor: isolatedFloor,
                                neuralBeforeEvict: neuralBeforeEvict,
                                minDrop: LocalCleanupModelStore.minimumNeuralEngineLedgerDelta
                            )
                            try Task.checkCancellation()
                            guard !(abortGate.withLock { $0 } && shouldAbortBeforeLoad?() == true) else {
                                throw CancellationError()
                            }
                            let retryMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                            guard LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: retryMem) else {
                                loadGuard.recordDiagnostic(
                                    "Low headroom (\(retryMem.available >> 20) MB free / \(retryMem.limit >> 20) MB limit)"
                                )
                                throw LocalCleanupRuntimeError.lowMemoryHeadroom
                            }
                        }
                    }
                    throw LocalCleanupRuntimeError.verificationInconclusive
                }
                await self?.completeInFlightLoad(id: loadID, result: .success(loaded))
            } catch {
                await self?.completeInFlightLoad(id: loadID, result: .failure(error))
            }
        }
        flight.task = loadTask

        return try await awaitInFlightLoad(flight)
    }

    private func awaitInFlightLoad(_ flight: InFlightLoad) async throws -> LoadResultValue {
        let loadID = flight.id
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    if self.inFlightLoad?.id == loadID, flight.waiters.isEmpty {
                        self.inFlightLoad = nil
                        flight.task?.cancel()
                    }
                    return
                }
                if let terminal = flight.terminalResult {
                    continuation.resume(with: terminal)
                    return
                }
                guard self.inFlightLoad?.id == loadID else {
                    continuation.resume(throwing: LocalCleanupRuntimeError.lowMemoryHeadroom)
                    return
                }
                flight.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(loadID: loadID, waiterID: waiterID) }
        }
    }

    /// Commits a freshly loaded runtime strictly while the matching load is still current and
    /// un-evicted, guaranteeing `coordinator.setResident(true)` can never outlive `cachedRuntime`.
    private func commitLoadedRuntimeIfCurrent(
        _ loaded: LocalCleanupRuntime,
        installed: LocalCleanupModelStore.Installed,
        loadID: UUID,
        startEpoch: UInt64,
        postLoadSnapshot: CohereNanoModelStore.KeyboardMemorySnapshot,
        allowCaching: Bool = true
    ) -> CommitOutcome {
        guard let active = inFlightLoad,
              active.id == loadID,
              evictionEpoch == startEpoch,
              !active.waiters.isEmpty else {
            return .evicted
        }
        guard allowCaching else {
            cachedInstalled = nil
            cachedRuntime = nil
            coordinator.setResident(false, for: .localCleanup)
            return .ephemeralNotCached
        }
        let hasLiveWaiter = active.hasLiveCleanupRequest.withLock { $0 }
        if !Self.shouldRetainColdPrewarmResult(
            receivedMemoryWarning: active.receivedMemoryWarning,
            hasLiveCleanupRequest: hasLiveWaiter,
            postLoadSnapshot: postLoadSnapshot
        ) {
            cachedInstalled = nil
            cachedRuntime = nil
            coordinator.setResident(false, for: .localCleanup)
            return .warmedOnDiskReleased
        }
        cachedInstalled = installed
        cachedRuntime = loaded
        coordinator.setResident(true, for: .localCleanup)
        return .committed
    }

    private func completeInFlightLoad(
        id loadID: UUID,
        result: Result<LoadResultValue, Error>
    ) {
        guard let active = inFlightLoad, active.id == loadID else { return }
        inFlightLoad = nil
        active.terminalResult = result
        let waiters = active.waiters.values
        active.waiters.removeAll()
        for continuation in waiters {
            continuation.resume(with: result)
        }
    }

    private func cancelWaiter(loadID: UUID, waiterID: UUID) {
        guard let active = inFlightLoad, active.id == loadID else { return }
        guard let continuation = active.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: CancellationError())
        if active.waiters.isEmpty {
            inFlightLoad = nil
            active.terminalResult = .failure(CancellationError())
            active.task?.cancel()
        }
    }

    private func failWaiters(of active: InFlightLoad, with error: Error) {
        active.terminalResult = .failure(error)
        let waiters = active.waiters.values
        active.waiters.removeAll()
        for continuation in waiters {
            continuation.resume(throwing: error)
        }
    }

    /// Drops any idle cached runtime immediately on a memory warning, while keeping an active
    /// cold E5RT prewarm (`isColdPrewarm && !hasLiveCleanupRequest`) alive so Core ML finishes
    /// compiling both `decode` and `prefill` onto disk rather than aborting Stage 2 mid-compile.
    /// Live cleanup requests and warm/speculative prewarms still fail immediately with
    /// recoverable `.lowMemoryHeadroom` to stay clear of the keyboard Jetsam ceiling.
    public func handleMemoryWarning() {
        generation &+= 1
        evictionTask?.cancel()
        evictionTask = nil
        backgroundPrefillFlight?.receivedMemoryWarning.withLock { $0 = true }
        if let active = inFlightLoad {
            let preserveColdPrewarm = active.isColdPrewarm && !active.hasLiveCleanupRequest.withLock { $0 }
            if preserveColdPrewarm {
                active.receivedMemoryWarning = true
            } else {
                evictionEpoch &+= 1
                inFlightLoad = nil
                active.task?.cancel()
                failWaiters(of: active, with: LocalCleanupRuntimeError.lowMemoryHeadroom)
            }
        }
        if let dropped = cachedRuntime {
            cachedRuntime = nil
            cachedInstalled = nil
            coordinator.setResident(false, for: .localCleanup)
            Task.detached(priority: .utility) { _ = dropped }
        }
    }

    public func evictNow() {
        generation &+= 1
        evictionEpoch &+= 1
        evictionTask?.cancel()
        evictionTask = nil
        if let bgPrefill = backgroundPrefillFlight {
            backgroundPrefillFlight = nil
            bgPrefill.cancelled.withLock { $0 = true }
            bgPrefill.task?.cancel()
        }
        if let active = inFlightLoad {
            inFlightLoad = nil
            active.task?.cancel()
            // Fail waiting callers with recoverable `.lowMemoryHeadroom` (not `CancellationError`)
            // so a live dictation cleanly falls back to raw transcript instead of dropping.
            failWaiters(of: active, with: LocalCleanupRuntimeError.lowMemoryHeadroom)
        }
        let dropped = cachedRuntime
        cachedRuntime = nil
        cachedInstalled = nil
        coordinator.setResident(false, for: .localCleanup)
        if let dropped {
            Task.detached(priority: .utility) { _ = dropped }
        }
    }

    /// Evicts the cached runtime only when the keyboard controller owner epoch is still current
    /// and Clear Local is idle (used by delayed teardown eviction to avoid wiping a newer VC's runtime).
    public func evictIfOwnerMatches(
        expectedEpoch: UInt64,
        coordinator: OnDeviceModelCoordinator = .shared
    ) {
        guard coordinator.isCurrentOwnerEpoch(expectedEpoch),
              activeCleanCount == 0,
              inFlightLoad == nil else {
            return
        }
        guard cachedRuntime != nil else { return }
        if coordinator.isLoadInFlight {
            scheduleOwnerGuardedEvictionRetry(expectedEpoch: expectedEpoch, coordinator: coordinator)
            return
        }
        evictNow()
    }

    /// Evicts the cached runtime only when idle so a peer model (e.g. Cohere Nano) can reclaim memory
    /// or re-measure Neural Engine placement cleanly without disrupting an active cleanup call.
    @discardableResult
    public func evictIfIdleForPeer() -> Bool {
        guard activeCleanCount == 0, inFlightLoad == nil, let dropped = cachedRuntime else {
            return false
        }
        generation &+= 1
        evictionEpoch &+= 1
        evictionTask?.cancel()
        evictionTask = nil
        cachedRuntime = nil
        cachedInstalled = nil
        coordinator.setResident(false, for: .localCleanup)
        Task.detached(priority: .utility) { _ = dropped }
        return true
    }

    private func scheduleOwnerGuardedEvictionRetry(
        expectedEpoch: UInt64,
        coordinator: OnDeviceModelCoordinator
    ) {
        generation &+= 1
        let expectedGen = generation
        evictionTask?.cancel()
        evictionTask = Task { [weak self] in
            try? await Task.sleep(for: Self.deferredIdleRetryDelay)
            guard !Task.isCancelled, let self else { return }
            await self.evictIfOwnerMatchesAfterDelay(
                expectedGeneration: expectedGen,
                expectedEpoch: expectedEpoch,
                coordinator: coordinator
            )
        }
    }

    private func evictIfOwnerMatchesAfterDelay(
        expectedGeneration: UInt64,
        expectedEpoch: UInt64,
        coordinator: OnDeviceModelCoordinator
    ) {
        guard generation == expectedGeneration else { return }
        evictIfOwnerMatches(expectedEpoch: expectedEpoch, coordinator: coordinator)
    }

    private func scheduleEviction(delay: Duration? = nil) {
        generation &+= 1
        let expectedGen = generation
        let waitDuration = delay ?? idleTTL
        evictionTask?.cancel()
        evictionTask = Task { [weak self] in
            try? await Task.sleep(for: waitDuration)
            guard !Task.isCancelled, let self else { return }
            await self.evictIfIdle(expectedGeneration: expectedGen)
        }
    }

    private func evictIfIdle(expectedGeneration: UInt64) {
        guard generation == expectedGeneration, activeCleanCount == 0, inFlightLoad == nil else {
            return
        }
        if coordinator.isLoadInFlight {
            scheduleEviction(delay: Self.deferredIdleRetryDelay)
            return
        }
        evictionEpoch &+= 1
        let dropped = cachedRuntime
        cachedRuntime = nil
        cachedInstalled = nil
        evictionTask = nil
        coordinator.setResident(false, for: .localCleanup)
        if let dropped {
            Task.detached(priority: .utility) { _ = dropped }
        }
    }
}
