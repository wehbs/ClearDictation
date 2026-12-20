import Accelerate
import CoreML
import Foundation

public enum LocalCleanupRuntimeError: Error, LocalizedError, Equatable {
    case modelNotInstalled
    case hardwareUnsupported
    case keyboardLoadPaused
    case lowMemoryHeadroom
    case neuralEngineUnavailable
    case invalidResourceSize(String)
    case invalidTokenizer(String)
    case invalidModelShape
    case nonFiniteLogits
    case missingOutput(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled:
            "Download Clear Local in Clear Dictation Settings."
        case .hardwareUnsupported:
            "Clear Local requires an 8 GB+ iPhone."
        case .keyboardLoadPaused:
            "Clear Local paused after a memory limit — tap Retry in Settings."
        case .lowMemoryHeadroom:
            "Keyboard memory is tight for local cleanup."
        case .neuralEngineUnavailable:
            "Clear Local requires the Neural Engine."
        case .invalidResourceSize:
            "The Clear Local cleanup model files are damaged."
        case .invalidTokenizer:
            "The Clear Local tokenizer could not be loaded."
        case .invalidModelShape:
            "The Clear Local cleanup model has an unexpected layout."
        case .nonFiniteLogits:
            "Clear Local produced an invalid result."
        case .missingOutput:
            "Clear Local did not return a result."
        }
    }
}

/// Core ML 100%-ANE runtime for Clear Dictation's fine-tuned `LFM3-1.7B` (`mixed_8_4` QAT)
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
    private static let maxSingleChunkTranscriptTokens = 100

    private struct BundleMetadata: Decodable {
        let prefillChunkLen: Int?
        let promptContract: String?

        enum CodingKeys: String, CodingKey {
            case prefillChunkLen = "prefill_chunk_len"
            case promptContract = "prompt_contract"
        }
    }

    private let decodeModel: MLModel
    private let prefillModel: MLModel?
    public let prefillChunkLen: Int
    public let promptContract: LocalCleanupPromptContract
    private let embedTokensData: Data
    private let embedScalesData: Data
    private let ropeCosFullData: Data
    private let ropeSinFullData: Data
    private let ropeCosSlidingData: Data
    private let ropeSinSlidingData: Data
    private let tokenizer: LocalCleanupTokenizer
    private let eosTokenIDs: Set<Int>

    public var supportsChunkedPrefill: Bool {
        prefillModel != nil && prefillChunkLen > 1
    }

    public init(installed: LocalCleanupModelStore.Installed) throws {
        try Task.checkCancellation()
        embedTokensData = try Self.mapFile(
            installed.embedTokens,
            expectedBytes: Self.vocabSize * Self.hiddenSize
        )
        embedScalesData = try Self.mapFile(
            installed.embedScales,
            expectedBytes: Self.vocabSize * MemoryLayout<Float16>.size
        )
        let ropeExpectedBytes = Self.maxSeqLen * Self.headDim * MemoryLayout<Float16>.size
        ropeCosFullData = try Self.mapFile(installed.ropeCosFull, expectedBytes: ropeExpectedBytes)
        ropeSinFullData = try Self.mapFile(installed.ropeSinFull, expectedBytes: ropeExpectedBytes)
        ropeCosSlidingData = try Self.mapFile(installed.ropeCosSliding, expectedBytes: ropeExpectedBytes)
        ropeSinSlidingData = try Self.mapFile(installed.ropeSinSliding, expectedBytes: ropeExpectedBytes)

        do {
            tokenizer = try LocalCleanupTokenizer(
                jsonURL: installed.tokenizer,
                cacheURL: installed.tokenizerCache
            )
        } catch {
            throw LocalCleanupRuntimeError.invalidTokenizer(error.localizedDescription)
        }
        eosTokenIDs = [Int(tokenizer.imEndTokenID), Int(tokenizer.endOfTextTokenID)]

        let declaredPrefillChunk: Int
        let resolvedContract: LocalCleanupPromptContract
        if let metaData = try? Data(contentsOf: installed.metadata),
           let meta = try? JSONDecoder().decode(BundleMetadata.self, from: metaData) {
            if let chunkLen = meta.prefillChunkLen, chunkLen > 1 {
                declaredPrefillChunk = chunkLen
            } else {
                declaredPrefillChunk = 0
            }
            resolvedContract = LocalCleanupPromptContract.resolved(from: meta.promptContract)
        } else {
            declaredPrefillChunk = 0
            resolvedContract = .flat
        }
        promptContract = resolvedContract

        try Task.checkCancellation()
        let decodeConfig = MLModelConfiguration()
        // Never `.all`: GPU weight copies spike dirty memory inside the keyboard extension.
        decodeConfig.computeUnits = .cpuAndNeuralEngine
        let loadedDecode: MLModel
        if declaredPrefillChunk > 1 {
            decodeConfig.functionName = "decode"
            if let multiFuncDecode = try? MLModel(contentsOf: installed.model, configuration: decodeConfig) {
                loadedDecode = multiFuncDecode
            } else {
                decodeConfig.functionName = nil
                loadedDecode = try MLModel(contentsOf: installed.model, configuration: decodeConfig)
            }
        } else {
            loadedDecode = try MLModel(contentsOf: installed.model, configuration: decodeConfig)
        }
        decodeModel = loadedDecode

        guard Self.matchesShape(decodeModel, input: "hidden_states", expected: [1, 1, Self.hiddenSize]),
              Self.matchesShape(decodeModel, input: "k_cache", expected: [Self.numAttnLayers, Self.numKVHeads, Self.maxSeqLen, Self.headDim]),
              Self.matchesShape(decodeModel, input: "conv_states", expected: [Self.numConvLayers, Self.hiddenSize, Self.convStateWidth]) else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }

        var loadedPrefill: MLModel?
        var resolvedPrefillChunk = 0
        if declaredPrefillChunk > 1 {
            try Task.checkCancellation()
            let prefillConfig = MLModelConfiguration()
            prefillConfig.computeUnits = .cpuAndNeuralEngine
            prefillConfig.functionName = "prefill"
            if let candidate = try? MLModel(contentsOf: installed.model, configuration: prefillConfig),
               Self.matchesShape(candidate, input: "hidden_states", expected: [1, declaredPrefillChunk, Self.hiddenSize]),
               Self.matchesShape(candidate, input: "k_cache", expected: [Self.numAttnLayers, Self.numKVHeads, Self.maxSeqLen, Self.headDim]),
               Self.matchesShape(candidate, input: "conv_states", expected: [Self.numConvLayers, Self.hiddenSize, Self.convStateWidth]),
               Self.matchesShape(candidate, input: "attn_bias_full", expected: [1, 1, declaredPrefillChunk, Self.maxSeqLen + declaredPrefillChunk]),
               Self.matchesShape(candidate, input: "attn_bias_sliding", expected: [1, 1, declaredPrefillChunk, Self.maxSeqLen + declaredPrefillChunk]),
               Self.matchesShape(candidate, input: "rope_cos_full", expected: [1, 1, declaredPrefillChunk, Self.headDim]) {
                loadedPrefill = candidate
                resolvedPrefillChunk = declaredPrefillChunk
            }
        }
        prefillModel = loadedPrefill
        prefillChunkLen = resolvedPrefillChunk
    }

    /// Cleans a dictated English transcript using the local 100%-ANE model, applying contextual
    /// dictionary entries, snippets, styles, custom instructions, and read-only cursor context.
    public func clean(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) throws -> String {
        let trimmedRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else { return "" }

        let rawTokenCount = tokenizer.encode(trimmedRaw).count
        if rawTokenCount <= Self.maxSingleChunkTranscriptTokens {
            return try cleanSingleChunk(
                rawTranscript: trimmedRaw,
                config: config,
                cursorContext: cursorContext,
                onPartialText: onPartialText
            )
        }

        // Long dictation (> ~75 words): split cleanly at sentence boundaries so each window keeps
        // the full contextual dictionary comfortably inside the 512-token ANE context limit.
        let chunks = Self.splitLongTranscript(trimmedRaw, tokenizer: tokenizer, maxTokensPerChunk: 85)
        var cleanedParts: [String] = []
        cleanedParts.reserveCapacity(chunks.count)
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
            let part = try cleanSingleChunk(
                rawTranscript: chunk,
                config: config,
                cursorContext: chunkCursor,
                onPartialText: chunkPartial
            )
            if !part.isEmpty {
                cleanedParts.append(part)
            }
        }
        return cleanedParts.joined(separator: " ")
    }

    private func startSlot(forPromptCount count: Int) -> Int {
        if supportsChunkedPrefill && count > 1 {
            let prefixCount = count - 1
            let numChunks = (prefixCount + prefillChunkLen - 1) / prefillChunkLen
            return numChunks * prefillChunkLen + 1
        }
        return count
    }

    private func cleanSingleChunk(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext?,
        onPartialText: (@Sendable (String) -> Void)?
    ) throws -> String {
        let transcriptTokens = tokenizer.encode(rawTranscript).count
        // Cleaned dictation is roughly 0.9x-1.25x raw token length; reserve realistic headroom
        // instead of starving <dict> on 50-90 word dictations.
        let desiredOutputBudget = min(160, max(48, (transcriptTokens * 5) / 4 + 24))
        let (promptIDs, retrievedCandidates) = buildFittingPromptIDs(
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            desiredOutputBudget: desiredOutputBudget
        )
        let startSlot = self.startSlot(forPromptCount: promptIDs.count)
        guard !promptIDs.isEmpty, startSlot < Self.maxSeqLen - 4 else {
            return rawTranscript
        }

        let maxNewTokens = min(Self.maxSeqLen - startSlot, desiredOutputBudget)
        let generatedText = try autoreleasepool {
            try runAutoregressiveDecode(
                promptIDs: promptIDs,
                maxNewTokens: maxNewTokens,
                onPartialText: onPartialText
            )
        }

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
                rawTranscript: rawTranscript
            )
        } else {
            postProcessed = spellSnapped
        }

        return Self.normalizeOutput(
            postProcessed,
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext
        )
    }

    private func buildFittingPromptIDs(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext?,
        desiredOutputBudget: Int
    ) -> (ids: [Int32], candidates: [LocalCleanupSpanRetriever.Candidate]) {
        let attempts: [(dictCap: Int, snipCap: Int, includeCursor: Bool, onlyDifferingDict: Bool, includeCustomInstructions: Bool)] = [
            (LocalCleanupPromptBuilder.defaultMaxDictEntries, LocalCleanupPromptBuilder.defaultMaxSnippets, true, false, true),
            (LocalCleanupPromptBuilder.defaultMaxDictEntries, LocalCleanupPromptBuilder.defaultMaxSnippets, true, true, true),
            (8, 6, true, true, true),
            (4, 4, false, true, true),
            (0, 0, false, true, true),
            (0, 0, false, true, false),
        ]
        var lastIDs: [Int32] = []
        var lastCandidates: [LocalCleanupSpanRetriever.Candidate] = []
        for attempt in attempts {
            let candidates: [LocalCleanupSpanRetriever.Candidate]
            if promptContract == .spanDirect && attempt.dictCap > 0 {
                let rawCands = LocalCleanupSpanRetriever.retrieveCandidates(
                    vocabulary: config.effectiveVocabulary,
                    transcript: rawTranscript,
                    maxTotal: min(attempt.dictCap, 12)
                )
                if attempt.onlyDifferingDict {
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
            if !attempt.includeCustomInstructions {
                attemptConfig.customInstructions = ""
            }
            let prompt = LocalCleanupPromptBuilder.renderChatPrompt(
                transcript: rawTranscript,
                config: attemptConfig,
                cursorContext: attempt.includeCursor ? cursorContext : nil,
                filterDictionary: true,
                maxDictEntries: attempt.dictCap,
                maxSnippets: attempt.snipCap,
                contract: promptContract,
                precomputedCandidates: promptContract == .spanDirect ? candidates : nil
            )
            let ids = tokenizer.encode(prompt)
            lastIDs = ids
            lastCandidates = candidates
            let slot = self.startSlot(forPromptCount: ids.count)
            if slot + desiredOutputBudget <= Self.maxSeqLen {
                return (ids, candidates)
            }
        }
        // Never slice off `<|startoftext|><|im_start|>system` from the front of the prompt: if
        // even the minimal framing exceeds `maxSeqLen`, let `cleanSingleChunk` fall back cleanly
        // to returning `rawTranscript`.
        let finalSlot = self.startSlot(forPromptCount: lastIDs.count)
        guard finalSlot < Self.maxSeqLen - 16 else {
            return ([], lastCandidates)
        }
        return (lastIDs, lastCandidates)
    }

    private func runAutoregressiveDecode(
        promptIDs: [Int32],
        maxNewTokens: Int,
        onPartialText: (@Sendable (String) -> Void)?
    ) throws -> String {
        let kvCount = Self.numAttnLayers * Self.numKVHeads * Self.maxSeqLen * Self.headDim
        let kCache = try MLMultiArray(
            shape: [
                NSNumber(value: Self.numAttnLayers),
                NSNumber(value: Self.numKVHeads),
                NSNumber(value: Self.maxSeqLen),
                NSNumber(value: Self.headDim),
            ],
            dataType: .float16
        )
        let vCache = try MLMultiArray(
            shape: [
                NSNumber(value: Self.numAttnLayers),
                NSNumber(value: Self.numKVHeads),
                NSNumber(value: Self.maxSeqLen),
                NSNumber(value: Self.headDim),
            ],
            dataType: .float16
        )
        let kPtr = kCache.dataPointer.bindMemory(to: Float16.self, capacity: kvCount)
        let vPtr = vCache.dataPointer.bindMemory(to: Float16.self, capacity: kvCount)
        memset(kPtr, 0, kvCount * MemoryLayout<Float16>.size)
        memset(vPtr, 0, kvCount * MemoryLayout<Float16>.size)

        let convCount = Self.numConvLayers * Self.hiddenSize * Self.convStateWidth
        let convStates = try MLMultiArray(
            shape: [
                NSNumber(value: Self.numConvLayers),
                NSNumber(value: Self.hiddenSize),
                NSNumber(value: Self.convStateWidth),
            ],
            dataType: .float16
        )
        let convPtr = convStates.dataPointer.bindMemory(to: Float16.self, capacity: convCount)
        memset(convPtr, 0, convCount * MemoryLayout<Float16>.size)

        let hiddenStates = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.hiddenSize)], dataType: .float16)
        let ropeCosFull = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        let ropeSinFull = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        let ropeCosSliding = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        let ropeSinSliding = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        let attnBiasFull = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.maxSeqLen + 1)], dataType: .float16)
        let attnBiasSliding = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.maxSeqLen + 1)], dataType: .float16)

        let hiddenPtr = hiddenStates.dataPointer.bindMemory(to: Float16.self, capacity: Self.hiddenSize)
        let cosFPtr = ropeCosFull.dataPointer.bindMemory(to: Float16.self, capacity: Self.headDim)
        let sinFPtr = ropeSinFull.dataPointer.bindMemory(to: Float16.self, capacity: Self.headDim)
        let cosSPtr = ropeCosSliding.dataPointer.bindMemory(to: Float16.self, capacity: Self.headDim)
        let sinSPtr = ropeSinSliding.dataPointer.bindMemory(to: Float16.self, capacity: Self.headDim)
        let biasFPtr = attnBiasFull.dataPointer.bindMemory(to: Float16.self, capacity: Self.maxSeqLen + 1)
        let biasSPtr = attnBiasSliding.dataPointer.bindMemory(to: Float16.self, capacity: Self.maxSeqLen + 1)

        for i in 0..<Self.maxSeqLen {
            biasFPtr[i] = Self.maskNegInf
            biasSPtr[i] = Self.maskNegInf
        }
        biasFPtr[Self.maxSeqLen] = Float16(0.0)
        biasSPtr[Self.maxSeqLen] = Float16(0.0)

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "hidden_states": MLFeatureValue(multiArray: hiddenStates),
            "rope_cos_full": MLFeatureValue(multiArray: ropeCosFull),
            "rope_sin_full": MLFeatureValue(multiArray: ropeSinFull),
            "attn_bias_full": MLFeatureValue(multiArray: attnBiasFull),
            "k_cache": MLFeatureValue(multiArray: kCache),
            "v_cache": MLFeatureValue(multiArray: vCache),
            "conv_states": MLFeatureValue(multiArray: convStates),
            "rope_cos_sliding": MLFeatureValue(multiArray: ropeCosSliding),
            "rope_sin_sliding": MLFeatureValue(multiArray: ropeSinSliding),
            "attn_bias_sliding": MLFeatureValue(multiArray: attnBiasSliding),
        ])

        var embedScratch = [Float](repeating: 0, count: Self.hiddenSize)
        var chunkLogitsScratch = [Float](repeating: 0, count: Self.logitChunkSize)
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
            guard tokenID >= 0 && tokenID < Self.vocabSize else {
                throw LocalCleanupRuntimeError.nonFiniteLogits
            }
            return try autoreleasepool {
                fillTokenEmbedding(tokenID: tokenID, into: hiddenPtr, scratch: &embedScratch)
                let ropeByteOffset = rpos * Self.headDim * MemoryLayout<Float16>.size
                let ropeBytes = Self.headDim * MemoryLayout<Float16>.size
                _ = ropeCosFullData.withUnsafeBytes { raw in
                    memcpy(cosFPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                }
                _ = ropeSinFullData.withUnsafeBytes { raw in
                    memcpy(sinFPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                }
                _ = ropeCosSlidingData.withUnsafeBytes { raw in
                    memcpy(cosSPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                }
                _ = ropeSinSlidingData.withUnsafeBytes { raw in
                    memcpy(sinSPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                }

                if unmaskPrev && slot > pad {
                    biasFPtr[slot - 1] = Float16(0.0)
                    biasSPtr[slot - 1] = Float16(0.0)
                    let evict = slot - Self.slidingWindow
                    if evict >= pad {
                        biasSPtr[evict] = Self.maskNegInf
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
                try Self.scatterKV(from: newK, into: kPtr, pos: slot)
                try Self.scatterKV(from: newV, into: vPtr, pos: slot)
                try Self.copyConvStates(from: newConv, into: convPtr, count: convCount)

                guard computeNextToken else { return 0 }
                return try Self.argmaxChunkedLogits(from: output, scratch: &chunkLogitsScratch)
            }
        }

        // Prefill prompt tokens (chunked left-padded ANE prefill when available, else S=1 fallback).
        var nextToken = 0
        let pad: Int
        var slot: Int
        var rpos: Int

        if let prefillModel, prefillChunkLen > 1, promptIDs.count > 1 {
            let chunkLen = prefillChunkLen
            let prefixCount = promptIDs.count - 1
            let lastTokenID = Int(promptIDs[prefixCount])
            let numChunks = (prefixCount + chunkLen - 1) / chunkLen
            let totalPre = numChunks * chunkLen
            let leftPad = totalPre - prefixCount

            if totalPre < Self.maxSeqLen {
                try autoreleasepool {
                    let hChunk = try MLMultiArray(
                        shape: [1, NSNumber(value: chunkLen), NSNumber(value: Self.hiddenSize)],
                        dataType: .float16
                    )
                    let cfChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: Self.headDim)],
                        dataType: .float16
                    )
                    let sfChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: Self.headDim)],
                        dataType: .float16
                    )
                    let csChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: Self.headDim)],
                        dataType: .float16
                    )
                    let ssChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: Self.headDim)],
                        dataType: .float16
                    )
                    let biasRowLen = Self.maxSeqLen + chunkLen
                    let bfChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: biasRowLen)],
                        dataType: .float16
                    )
                    let bsChunk = try MLMultiArray(
                        shape: [1, 1, NSNumber(value: chunkLen), NSNumber(value: biasRowLen)],
                        dataType: .float16
                    )

                    let hChunkPtr = hChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * Self.hiddenSize)
                    let cfPtr = cfChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * Self.headDim)
                    let sfPtr = sfChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * Self.headDim)
                    let csPtr = csChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * Self.headDim)
                    let ssPtr = ssChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * Self.headDim)
                    let bfPtr = bfChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * biasRowLen)
                    let bsPtr = bsChunk.dataPointer.bindMemory(to: Float16.self, capacity: chunkLen * biasRowLen)

                    let prefillProvider = try MLDictionaryFeatureProvider(dictionary: [
                        "hidden_states": MLFeatureValue(multiArray: hChunk),
                        "rope_cos_full": MLFeatureValue(multiArray: cfChunk),
                        "rope_sin_full": MLFeatureValue(multiArray: sfChunk),
                        "attn_bias_full": MLFeatureValue(multiArray: bfChunk),
                        "k_cache": MLFeatureValue(multiArray: kCache),
                        "v_cache": MLFeatureValue(multiArray: vCache),
                        "conv_states": MLFeatureValue(multiArray: convStates),
                        "rope_cos_sliding": MLFeatureValue(multiArray: csChunk),
                        "rope_sin_sliding": MLFeatureValue(multiArray: ssChunk),
                        "attn_bias_sliding": MLFeatureValue(multiArray: bsChunk),
                    ])
                    var prefillOptions = makePrefillPredictionOptions(prefillModel: prefillModel, chunkLen: chunkLen)

                    let hChunkBytes = chunkLen * Self.hiddenSize * MemoryLayout<Float16>.size
                    let ropeChunkBytes = chunkLen * Self.headDim * MemoryLayout<Float16>.size
                    let ropeRowBytes = Self.headDim * MemoryLayout<Float16>.size
                    let biasTotalCount = chunkLen * biasRowLen

                    for ci in 0..<numChunks {
                        try Task.checkCancellation()
                        let slotStart = ci * chunkLen
                        memset(hChunkPtr, 0, hChunkBytes)
                        memset(cfPtr, 0, ropeChunkBytes)
                        memset(sfPtr, 0, ropeChunkBytes)
                        memset(csPtr, 0, ropeChunkBytes)
                        memset(ssPtr, 0, ropeChunkBytes)
                        for idx in 0..<biasTotalCount {
                            bfPtr[idx] = Self.maskNegInf
                            bsPtr[idx] = Self.maskNegInf
                        }

                        for q in 0..<chunkLen {
                            let gpos = slotStart + q
                            let bfRow = bfPtr + q * biasRowLen
                            let bsRow = bsPtr + q * biasRowLen
                            if gpos < leftPad {
                                bfRow[Self.maxSeqLen + q] = Float16(0.0)
                                bsRow[Self.maxSeqLen + q] = Float16(0.0)
                            } else {
                                let tokenPos = gpos - leftPad
                                let tid = Int(promptIDs[tokenPos])
                                guard tid >= 0 && tid < Self.vocabSize else {
                                    throw LocalCleanupRuntimeError.nonFiniteLogits
                                }
                                fillTokenEmbedding(
                                    tokenID: tid,
                                    into: hChunkPtr + q * Self.hiddenSize,
                                    scratch: &embedScratch
                                )
                                let ropeByteOffset = tokenPos * ropeRowBytes
                                _ = ropeCosFullData.withUnsafeBytes { raw in
                                    memcpy(cfPtr + q * Self.headDim, raw.baseAddress!.advanced(by: ropeByteOffset), ropeRowBytes)
                                }
                                _ = ropeSinFullData.withUnsafeBytes { raw in
                                    memcpy(sfPtr + q * Self.headDim, raw.baseAddress!.advanced(by: ropeByteOffset), ropeRowBytes)
                                }
                                _ = ropeCosSlidingData.withUnsafeBytes { raw in
                                    memcpy(csPtr + q * Self.headDim, raw.baseAddress!.advanced(by: ropeByteOffset), ropeRowBytes)
                                }
                                _ = ropeSinSlidingData.withUnsafeBytes { raw in
                                    memcpy(ssPtr + q * Self.headDim, raw.baseAddress!.advanced(by: ropeByteOffset), ropeRowBytes)
                                }

                                if slotStart > leftPad {
                                    for k in leftPad..<slotStart {
                                        bfRow[k] = Float16(0.0)
                                    }
                                    let sLo = max(leftPad, gpos - Self.slidingWindow + 1)
                                    if sLo < slotStart {
                                        for k in sLo..<slotStart {
                                            bsRow[k] = Float16(0.0)
                                        }
                                    }
                                }
                                let qLo = max(0, leftPad - slotStart)
                                for k in qLo...q {
                                    bfRow[Self.maxSeqLen + k] = Float16(0.0)
                                }
                                let qsLo = max(qLo, q - Self.slidingWindow + 1)
                                for k in qsLo...q {
                                    bsRow[Self.maxSeqLen + k] = Float16(0.0)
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
                        try Self.scatterKVChunk(from: newK, into: kPtr, slotStart: slotStart, chunkLen: chunkLen)
                        try Self.scatterKVChunk(from: newV, into: vPtr, slotStart: slotStart, chunkLen: chunkLen)
                        try Self.copyConvStates(from: newConv, into: convPtr, count: convCount)
                    }
                }

                if totalPre > leftPad {
                    for k in leftPad..<totalPre {
                        biasFPtr[k] = Float16(0.0)
                    }
                    let sLo = max(leftPad, totalPre - Self.slidingWindow + 1)
                    for k in sLo..<totalPre {
                        biasSPtr[k] = Float16(0.0)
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

        // Autoregressive greedy decode.
        var generated: [Int32] = []
        generated.reserveCapacity(min(maxNewTokens, 96))
        var prevToken = -1
        var repeatCount = 0

        while generated.count < maxNewTokens && slot < Self.maxSeqLen && rpos < Self.maxSeqLen {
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
            if let trimCount = Self.detectNGramLoopTail(in: generated) {
                generated.removeLast(trimCount)
                break
            }

            if let onPartialText, generated.count >= 4, generated.count % 4 == 0 {
                let partial = tokenizer.decodeStreamingPrefix(generated, skipSpecialTokens: true)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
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

        return tokenizer.decode(generated, skipSpecialTokens: true)
    }

    // MARK: - Output Normalization & Truncation Guard

    /// Normalizes model output, strips any accidental thinking tags, applies shared cursor/style
    /// normalization, and guards against rare catastrophic 1-word truncations.
    public static func normalizeOutput(
        _ candidate: String,
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) -> String {
        var text = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if let closeThink = text.range(of: "</think>", options: [.caseInsensitive]) {
            text = String(text[closeThink.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let normalized = ClearDictationConstants.normalizeAppleCleanupOutput(
            text,
            rawTranscript: rawTranscript,
            cursorContext: cursorContext,
            style: config.style
        )
        if normalized.isEmpty {
            return rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if isSuspiciousTruncation(
            candidate: normalized,
            rawTranscript: rawTranscript,
            style: config.style,
            snippets: config.effectiveSnippets
        ) {
            return rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return normalized
    }

    /// Catches extreme collapse (e.g. a 12-word sentence collapsing to a single acronym like "HIPAA")
    /// when no self-correction cancellation cue, concise style, or snippet expansion explains it.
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

        // If the raw transcript includes a spoken cancellation/self-correction cue, short output
        // can legitimately result from cancelling most of the utterance.
        let lowerRaw = " " + rawTrimmed.lowercased() + " "
        let cancellationCues = [
            " scratch ", " cancel ", " delete ", " forget ", " never mind", " nevermind",
            " actually ", " wait ", " no ", " drop ", " skip ", " nix ", " instead",
        ]
        if cancellationCues.contains(where: { lowerRaw.contains($0) }) {
            return false
        }

        // If a snippet expansion matches the output, do not treat it as truncation.
        if snippets.values.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == candTrimmed }) {
            return false
        }

        return true
    }

    // MARK: - Low-Level Tensor & Vectorized Helpers

    private func fillTokenEmbedding(tokenID: Int, into dest: UnsafeMutablePointer<Float16>, scratch: inout [Float]) {
        var scale: Float = embedScalesData.withUnsafeBytes { raw in
            Float(raw.bindMemory(to: Float16.self)[tokenID])
        }
        embedTokensData.withUnsafeBytes { raw in
            let row = raw.baseAddress!
                .advanced(by: tokenID * Self.hiddenSize)
                .assumingMemoryBound(to: Int8.self)
            let count = Self.hiddenSize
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

    private func makeDecodePredictionOptions() -> MLPredictionOptions? {
        let outputs = decodeModel.modelDescription.outputDescriptionsByName
        guard let nkDesc = outputs["new_k"]?.multiArrayConstraint,
              let nvDesc = outputs["new_v"]?.multiArrayConstraint,
              let convDesc = outputs["new_conv_states"]?.multiArrayConstraint else {
            return nil
        }
        let kvShape: [NSNumber] = [
            NSNumber(value: Self.numAttnLayers),
            NSNumber(value: Self.numKVHeads),
            1,
            NSNumber(value: Self.headDim),
        ]
        let convShape: [NSNumber] = [
            NSNumber(value: Self.numConvLayers),
            NSNumber(value: Self.hiddenSize),
            NSNumber(value: Self.convStateWidth),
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
        for c in 0..<Self.numLogitChunks {
            let name = "logits_\(c)"
            guard let desc = outputs[name]?.multiArrayConstraint else { return nil }
            let shape = desc.shape.isEmpty
                ? [1, 1, NSNumber(value: Self.logitChunkSize)]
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
        let outputs = prefillModel.modelDescription.outputDescriptionsByName
        guard let nkDesc = outputs["new_k"]?.multiArrayConstraint,
              let nvDesc = outputs["new_v"]?.multiArrayConstraint,
              let convDesc = outputs["new_conv_states"]?.multiArrayConstraint else {
            return nil
        }
        let kvShape: [NSNumber] = [
            NSNumber(value: Self.numAttnLayers),
            NSNumber(value: Self.numKVHeads),
            NSNumber(value: chunkLen),
            NSNumber(value: Self.headDim),
        ]
        let convShape: [NSNumber] = [
            NSNumber(value: Self.numConvLayers),
            NSNumber(value: Self.hiddenSize),
            NSNumber(value: Self.convStateWidth),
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
        chunkLen: Int
    ) throws {
        let shape = src.shape
        let strides = src.strides
        guard shape.count == 4,
              strides.count == 4,
              shape[0].intValue == numAttnLayers,
              shape[1].intValue == numKVHeads,
              shape[2].intValue == chunkLen,
              shape[3].intValue == headDim,
              slotStart >= 0,
              slotStart + chunkLen <= maxSeqLen else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }

        let s0 = strides[0].intValue
        let s1 = strides[1].intValue
        let s2 = strides[2].intValue
        let s3 = strides[3].intValue
        let chunkElems = chunkLen * headDim
        let chunkBytes = chunkElems * MemoryLayout<Float16>.size
        let layerHeads = numAttnLayers * numKVHeads

        if src.dataType == .float16,
           s3 == 1,
           s2 == headDim,
           s1 == chunkElems,
           s0 == numKVHeads * chunkElems {
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: layerHeads * chunkElems)
            for lh in 0..<layerHeads {
                memcpy(
                    dst + (lh * maxSeqLen + slotStart) * headDim,
                    srcPtr + lh * chunkElems,
                    chunkBytes
                )
            }
            return
        }

        let srcSpan = (numAttnLayers - 1) * s0
            + (numKVHeads - 1) * s1
            + (chunkLen - 1) * s2
            + (headDim - 1) * s3 + 1
        switch src.dataType {
        case .float16:
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: srcSpan)
            for l in 0..<numAttnLayers {
                for h in 0..<numKVHeads {
                    let dstHead = dst + ((l * numKVHeads + h) * maxSeqLen + slotStart) * headDim
                    let headBase = l * s0 + h * s1
                    for t in 0..<chunkLen {
                        let dstRow = dstHead + t * headDim
                        let rowBase = headBase + t * s2
                        for d in 0..<headDim {
                            dstRow[d] = srcPtr[rowBase + d * s3]
                        }
                    }
                }
            }
        case .float32:
            let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: srcSpan)
            for l in 0..<numAttnLayers {
                for h in 0..<numKVHeads {
                    let dstHead = dst + ((l * numKVHeads + h) * maxSeqLen + slotStart) * headDim
                    let headBase = l * s0 + h * s1
                    for t in 0..<chunkLen {
                        let dstRow = dstHead + t * headDim
                        let rowBase = headBase + t * s2
                        for d in 0..<headDim {
                            dstRow[d] = Float16(srcPtr[rowBase + d * s3])
                        }
                    }
                }
            }
        default:
            throw LocalCleanupRuntimeError.invalidModelShape
        }
    }

    private static func scatterKV(from src: MLMultiArray, into dst: UnsafeMutablePointer<Float16>, pos: Int) throws {
        let shape = src.shape
        let strides = src.strides
        guard shape.count == 4,
              strides.count == 4,
              shape[0].intValue == numAttnLayers,
              shape[1].intValue == numKVHeads,
              shape[2].intValue == 1,
              shape[3].intValue == headDim else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }

        let s0 = strides[0].intValue
        let s1 = strides[1].intValue
        let s3 = strides[3].intValue
        let rowBytes = headDim * MemoryLayout<Float16>.size
        let layerHeads = numAttnLayers * numKVHeads

        if src.dataType == .float16, s3 == 1, s1 == headDim, s0 == numKVHeads * headDim {
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: layerHeads * headDim)
            for lh in 0..<layerHeads {
                memcpy(dst + (lh * maxSeqLen + pos) * headDim, srcPtr + lh * headDim, rowBytes)
            }
            return
        }

        let srcSpan = (numAttnLayers - 1) * s0 + (numKVHeads - 1) * s1 + (headDim - 1) * s3 + 1
        switch src.dataType {
        case .float16:
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: srcSpan)
            for l in 0..<numAttnLayers {
                for h in 0..<numKVHeads {
                    let dstRow = dst + ((l * numKVHeads + h) * maxSeqLen + pos) * headDim
                    let base = l * s0 + h * s1
                    for d in 0..<headDim {
                        dstRow[d] = srcPtr[base + d * s3]
                    }
                }
            }
        case .float32:
            let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: srcSpan)
            for l in 0..<numAttnLayers {
                for h in 0..<numKVHeads {
                    let dstRow = dst + ((l * numKVHeads + h) * maxSeqLen + pos) * headDim
                    let base = l * s0 + h * s1
                    for d in 0..<headDim {
                        dstRow[d] = Float16(srcPtr[base + d * s3])
                    }
                }
            }
        default:
            throw LocalCleanupRuntimeError.invalidModelShape
        }
    }

    private static func copyConvStates(from src: MLMultiArray, into dst: UnsafeMutablePointer<Float16>, count: Int) throws {
        let shape = src.shape
        let strides = src.strides
        guard shape.count == 3,
              strides.count == 3,
              shape[0].intValue == numConvLayers,
              shape[1].intValue == hiddenSize,
              shape[2].intValue == convStateWidth else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }

        let s0 = strides[0].intValue
        let s1 = strides[1].intValue
        let s2 = strides[2].intValue

        if src.dataType == .float16, s2 == 1, s1 == convStateWidth, s0 == hiddenSize * convStateWidth {
            memcpy(dst, src.dataPointer, count * MemoryLayout<Float16>.size)
            return
        }

        let srcSpan = (numConvLayers - 1) * s0 + (hiddenSize - 1) * s1 + (convStateWidth - 1) * s2 + 1
        var outIdx = 0
        switch src.dataType {
        case .float16:
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: srcSpan)
            for l in 0..<numConvLayers {
                for h in 0..<hiddenSize {
                    let base = l * s0 + h * s1
                    for k in 0..<convStateWidth {
                        dst[outIdx] = srcPtr[base + k * s2]
                        outIdx += 1
                    }
                }
            }
        case .float32:
            let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: srcSpan)
            for l in 0..<numConvLayers {
                for h in 0..<hiddenSize {
                    let base = l * s0 + h * s1
                    for k in 0..<convStateWidth {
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
        scratch: inout [Float]
    ) throws -> Int {
        var bestVal = -Float.infinity
        var bestID = 0
        var offset = 0

        for c in 0..<numLogitChunks {
            let name = "logits_\(c)"
            guard let arr = output.featureValue(for: name)?.multiArrayValue else {
                throw LocalCleanupRuntimeError.missingOutput(name)
            }
            let (chunkMaxVal, chunkMaxIdx, n) = try argmaxSingleChunk(arr, scratch: &scratch)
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
        scratch: inout [Float]
    ) throws -> (value: Float, index: Int, count: Int) {
        guard let lastDim = logits.shape.last else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }
        let n = lastDim.intValue
        guard n == logitChunkSize else {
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
        let count = tokens.count
        for period in 2...4 {
            let required = period * maxNGramRepeatCount
            guard count >= required else { continue }
            let start = count - required
            var allMatch = true
            for rep in 1..<maxNGramRepeatCount {
                let repStart = start + rep * period
                for i in 0..<period where tokens[start + i] != tokens[repStart + i] {
                    allMatch = false
                    break
                }
                if !allMatch { break }
            }
            if allMatch {
                return period * (maxNGramRepeatCount - 1)
            }
        }
        return nil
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

/// Serialized actor cache for `LocalCleanupRuntime` with idle eviction (`60 s`) and keyboard
/// Jetsam crash-guard integration.
public actor LocalCleanupRuntimeCache {
    public static let shared = LocalCleanupRuntimeCache()
    private static let idleTTL: Duration = .seconds(60)

    private struct LoadCoordinationState {
        var notedLaunch = false
        var isLoading = false
    }

    private var cachedInstalled: LocalCleanupModelStore.Installed?
    private var cachedRuntime: LocalCleanupRuntime?
    private var evictionTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private let loadCoordination = OSAllocatedUnfairLock(initialState: LoadCoordinationState())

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

    /// Pre-loads and compiles the Neural Engine E5RT shader cache inside the active process
    /// sandbox so the user's first dictation completes in sub-second latency.
    public func prewarm(
        installed: LocalCleanupModelStore.Installed? = nil,
        shouldAbortBeforeLoad: (@Sendable () -> Bool)? = nil
    ) async throws {
        evictionTask?.cancel()
        evictionTask = nil
        defer {
            if cachedRuntime != nil {
                scheduleEviction()
            }
        }
        try Task.checkCancellation()
        _ = try ensureLoaded(
            installed: installed,
            shouldAbortBeforeLoad: shouldAbortBeforeLoad
        )
    }

    public func clean(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        installed: LocalCleanupModelStore.Installed? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil,
        onModelLoadStateChanged: (@Sendable (Bool) -> Void)? = nil
    ) async throws -> String {
        evictionTask?.cancel()
        evictionTask = nil
        defer {
            if cachedRuntime != nil {
                scheduleEviction()
            }
        }
        try Task.checkCancellation()

        let runtime = try ensureLoaded(
            installed: installed,
            onLoadingChanged: onModelLoadStateChanged
        )

        let runMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        guard LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: runMem) else {
            // Release cached runtime immediately under tight headroom instead of pinning it in RAM.
            evictNow()
            throw LocalCleanupRuntimeError.lowMemoryHeadroom
        }

        return try runtime.clean(
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            onPartialText: onPartialText
        )
    }

    private func ensureLoaded(
        installed: LocalCleanupModelStore.Installed?,
        onLoadingChanged: (@Sendable (Bool) -> Void)? = nil,
        shouldAbortBeforeLoad: (@Sendable () -> Bool)? = nil
    ) throws -> LocalCleanupRuntime {
        let resolvedInstalled: LocalCleanupModelStore.Installed
        if let installed {
            resolvedInstalled = installed
        } else if let defaultInstalled = LocalCleanupModelStore.installed() {
            resolvedInstalled = defaultInstalled
        } else {
            throw LocalCleanupRuntimeError.modelNotInstalled
        }

        if let existing = cachedRuntime, cachedInstalled == resolvedInstalled {
            return existing
        }
        if cachedRuntime != nil {
            // Evict a superseded model version BEFORE measuring memory headroom or loading the replacement.
            cachedRuntime = nil
            cachedInstalled = nil
        }

        guard LocalCleanupModelStore.isKeyboardEligible() else {
            throw LocalCleanupRuntimeError.hardwareUnsupported
        }
        noteLaunchIfNeeded()
        let loadGuard = LocalCleanupModelStore.makeLoadGuard()
        guard !loadGuard.lastLoadWasInterrupted else {
            throw LocalCleanupRuntimeError.keyboardLoadPaused
        }
        let preMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        guard LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: preMem) else {
            loadGuard.recordDiagnostic(
                "Low headroom (\(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)"
            )
            throw LocalCleanupRuntimeError.lowMemoryHeadroom
        }

        // Atomically verify dismissal has not intervened before arming `beginLoad()` so
        // `handleDisappear()` can never interleave `markCleanDismissal()` ahead of `beginLoad()`.
        let armed = loadCoordination.withLock { state -> Bool in
            if shouldAbortBeforeLoad?() == true || Task.isCancelled {
                return false
            }
            loadGuard.recordDiagnostic(
                "Loading (\(preMem.footprint >> 20) MB used, \(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)"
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
            loadCoordination.withLock { state in
                state.isLoading = false
                loadGuard.finishLoad(succeeded: didSucceed)
            }
        }

        let loaded = try LocalCleanupRuntime(installed: resolvedInstalled)
        let postMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        if postMem.neural >= preMem.neural,
           postMem.neural - preMem.neural >= LocalCleanupModelStore.minimumNeuralEngineLedgerDelta {
            LocalCleanupModelStore.markANEPlanVerified(for: resolvedInstalled.marker)
        }
        succeeded = true
        LocalCleanupModelStore.markKeyboardRuntimeWarmed(for: resolvedInstalled.marker)
        loadGuard.recordDiagnostic(
            "Ready (\(postMem.footprint >> 20) MB used, \(postMem.available >> 20) MB free, \(postMem.neural >> 20) MB ANE)"
        )
        cachedInstalled = resolvedInstalled
        cachedRuntime = loaded
        return loaded
    }

    public func evictNow() {
        generation &+= 1
        evictionTask?.cancel()
        evictionTask = nil
        cachedRuntime = nil
        cachedInstalled = nil
    }

    private func scheduleEviction() {
        generation &+= 1
        let expectedGen = generation
        evictionTask?.cancel()
        evictionTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleTTL)
            guard !Task.isCancelled, let self else { return }
            await self.evictIfIdle(expectedGeneration: expectedGen)
        }
    }

    private func evictIfIdle(expectedGeneration: UInt64) {
        guard generation == expectedGeneration else { return }
        cachedRuntime = nil
        cachedInstalled = nil
        evictionTask = nil
    }
}
