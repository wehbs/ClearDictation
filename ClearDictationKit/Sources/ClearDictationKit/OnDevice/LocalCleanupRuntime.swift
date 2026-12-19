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
    private static let maxSingleChunkTranscriptTokens = 165

    private let model: MLModel
    private let embedTokensData: Data
    private let embedScalesData: Data
    private let ropeCosFullData: Data
    private let ropeSinFullData: Data
    private let ropeCosSlidingData: Data
    private let ropeSinSlidingData: Data
    private let tokenizer: LocalCleanupTokenizer
    private let eosTokenIDs: Set<Int>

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

        try Task.checkCancellation()
        let config = MLModelConfiguration()
        // Never `.all`: GPU weight copies spike dirty memory inside the keyboard extension.
        config.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: installed.model, configuration: config)

        guard Self.matchesShape(model, input: "hidden_states", expected: [1, 1, Self.hiddenSize]),
              Self.matchesShape(model, input: "k_cache", expected: [Self.numAttnLayers, Self.numKVHeads, Self.maxSeqLen, Self.headDim]),
              Self.matchesShape(model, input: "conv_states", expected: [Self.numConvLayers, Self.hiddenSize, Self.convStateWidth]) else {
            throw LocalCleanupRuntimeError.invalidModelShape
        }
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

        // Long dictation (> ~130 words): split cleanly at sentence boundaries so each window stays
        // comfortably inside the 512-token ANE context limit without truncating the tail.
        let chunks = Self.splitLongTranscript(trimmedRaw, tokenizer: tokenizer, maxTokensPerChunk: 140)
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

    private func cleanSingleChunk(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext?,
        onPartialText: (@Sendable (String) -> Void)?
    ) throws -> String {
        let transcriptTokens = tokenizer.encode(rawTranscript).count
        let desiredOutputBudget = min(200, max(64, transcriptTokens * 2 + 32))
        let promptIDs = buildFittingPromptIDs(
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            desiredOutputBudget: desiredOutputBudget
        )
        guard !promptIDs.isEmpty, promptIDs.count < Self.maxSeqLen - 4 else {
            return rawTranscript
        }

        let maxNewTokens = min(Self.maxSeqLen - promptIDs.count, desiredOutputBudget)
        let generatedText = try autoreleasepool {
            try runAutoregressiveDecode(
                promptIDs: promptIDs,
                maxNewTokens: maxNewTokens,
                onPartialText: onPartialText
            )
        }

        return Self.normalizeOutput(
            generatedText,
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
    ) -> [Int32] {
        let maxPromptTokens = Self.maxSeqLen - min(desiredOutputBudget, 180)
        let attempts: [(dictCap: Int, snipCap: Int, includeCursor: Bool)] = [
            (LocalCleanupPromptBuilder.defaultMaxDictEntries, LocalCleanupPromptBuilder.defaultMaxSnippets, true),
            (8, 6, true),
            (4, 4, false),
            (0, 0, false),
        ]
        var lastIDs: [Int32] = []
        for attempt in attempts {
            let prompt = LocalCleanupPromptBuilder.renderChatPrompt(
                transcript: rawTranscript,
                config: config,
                cursorContext: attempt.includeCursor ? cursorContext : nil,
                filterDictionary: true,
                maxDictEntries: attempt.dictCap,
                maxSnippets: attempt.snipCap
            )
            let ids = tokenizer.encode(prompt)
            lastIDs = ids
            if ids.count <= maxPromptTokens {
                return ids
            }
        }
        if lastIDs.count >= Self.maxSeqLen - 16 {
            return Array(lastIDs.suffix(Self.maxSeqLen - 16))
        }
        return lastIDs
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
        var predictionOptions: MLPredictionOptions? = makePredictionOptions()

        func runStep(tokenID: Int, pos: Int, computeNextToken: Bool) throws -> Int {
            try Task.checkCancellation()
            guard tokenID >= 0 && tokenID < Self.vocabSize else {
                throw LocalCleanupRuntimeError.nonFiniteLogits
            }
            return try autoreleasepool {
                fillTokenEmbedding(tokenID: tokenID, into: hiddenPtr, scratch: &embedScratch)
                let ropeByteOffset = pos * Self.headDim * MemoryLayout<Float16>.size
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

                if pos > 0 {
                    biasFPtr[pos - 1] = Float16(0.0)
                    biasSPtr[pos - 1] = Float16(0.0)
                    let evict = pos - Self.slidingWindow
                    if evict >= 0 {
                        biasSPtr[evict] = Self.maskNegInf
                    }
                }

                let output: any MLFeatureProvider
                if let options = predictionOptions {
                    do {
                        output = try model.prediction(from: provider, options: options)
                    } catch {
                        // Fall back cleanly if Core ML rejects custom outputBackings on this OS/device.
                        predictionOptions = nil
                        output = try model.prediction(from: provider)
                    }
                } else {
                    output = try model.prediction(from: provider)
                }

                guard let newK = output.featureValue(for: "new_k")?.multiArrayValue,
                      let newV = output.featureValue(for: "new_v")?.multiArrayValue,
                      let newConv = output.featureValue(for: "new_conv_states")?.multiArrayValue else {
                    throw LocalCleanupRuntimeError.missingOutput("state")
                }
                try Self.scatterKV(from: newK, into: kPtr, pos: pos)
                try Self.scatterKV(from: newV, into: vPtr, pos: pos)
                try Self.copyConvStates(from: newConv, into: convPtr, count: convCount)

                guard computeNextToken else { return 0 }
                return try Self.argmaxChunkedLogits(from: output, scratch: &chunkLogitsScratch)
            }
        }

        // Prefill prompt tokens.
        var nextToken = 0
        for (pos, tid) in promptIDs.enumerated() {
            let isLastPrompt = (pos == promptIDs.count - 1)
            nextToken = try runStep(tokenID: Int(tid), pos: pos, computeNextToken: isLastPrompt)
        }

        // Autoregressive greedy decode.
        var generated: [Int32] = []
        generated.reserveCapacity(min(maxNewTokens, 96))
        var pos = promptIDs.count
        var prevToken = -1
        var repeatCount = 0

        while generated.count < maxNewTokens && pos < Self.maxSeqLen {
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

            nextToken = try runStep(tokenID: nextToken, pos: pos, computeNextToken: true)
            pos += 1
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

    private func makePredictionOptions() -> MLPredictionOptions? {
        let outputs = model.modelDescription.outputDescriptionsByName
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

    private static func splitLongTranscript(
        _ text: String,
        tokenizer: LocalCleanupTokenizer,
        maxTokensPerChunk: Int
    ) -> [String] {
        // Split at sentence endings first; fall back to word boundaries if a sentence is giant.
        var sentences: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if ch == "." || ch == "?" || ch == "!" || ch == "\n" {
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

    private var cachedInstalled: LocalCleanupModelStore.Installed?
    private var cachedRuntime: LocalCleanupRuntime?
    private var evictionTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var notedLaunch = false

    public func clean(
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        installed: LocalCleanupModelStore.Installed? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        evictionTask?.cancel()
        evictionTask = nil
        try Task.checkCancellation()

        let resolvedInstalled: LocalCleanupModelStore.Installed
        if let installed {
            resolvedInstalled = installed
        } else if let defaultInstalled = LocalCleanupModelStore.installed() {
            resolvedInstalled = defaultInstalled
        } else {
            throw LocalCleanupRuntimeError.modelNotInstalled
        }

        let runtime: LocalCleanupRuntime
        if let existing = cachedRuntime, cachedInstalled == resolvedInstalled {
            runtime = existing
        } else {
            guard LocalCleanupModelStore.isKeyboardEligible() else {
                throw LocalCleanupRuntimeError.hardwareUnsupported
            }
            let loadGuard = LocalCleanupModelStore.makeLoadGuard()
            if !notedLaunch {
                notedLaunch = true
                loadGuard.noteLaunch()
            }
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
            loadGuard.recordDiagnostic(
                "Loading (\(preMem.footprint >> 20) MB used, \(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)"
            )
            loadGuard.beginLoad()
            var succeeded = false
            defer { loadGuard.finishLoad(succeeded: succeeded) }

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
            runtime = loaded
        }

        let runMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        guard LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: runMem) else {
            throw LocalCleanupRuntimeError.lowMemoryHeadroom
        }

        let cleaned = try runtime.clean(
            rawTranscript: rawTranscript,
            config: config,
            cursorContext: cursorContext,
            onPartialText: onPartialText
        )
        scheduleEviction()
        return cleaned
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
