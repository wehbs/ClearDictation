// Adapted from Hex (https://github.com/anomalyco/hex)
// Copyright (c) 2026 Christopher Langton — MIT License.
// See THIRD_PARTY_NOTICES.md for full license terms.

import Accelerate
import CoreML
import Foundation
import os

public enum CohereNanoRuntimeError: Error, LocalizedError, Equatable {
    case modelNotInstalled
    case hardwareUnsupported
    case keyboardLoadPaused
    case lowMemoryHeadroom
    case neuralEngineUnavailable
    case verificationInconclusive
    case loadFailed
    case invalidResourceSize(String)
    case invalidTokenizer
    case invalidModelShape
    case invalidAudio
    case nonFiniteLogits
    case missingOutput(String)
    case decoderLimitReached

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled:
            "Download Clear Speech in Clear Dictation Settings."
        case .hardwareUnsupported:
            "Clear Speech requires an 8 GB+ iPhone. Switch Model to Apple Speech in Settings."
        case .keyboardLoadPaused:
            "Clear Speech paused after a memory limit — tap Retry in Settings."
        case .lowMemoryHeadroom:
            "Keyboard memory is tight — tap Retry or try again."
        case .neuralEngineUnavailable:
            "Clear Speech requires the Apple Neural Engine. Switch Model to Apple Speech in Settings."
        case .verificationInconclusive:
            "Speech model couldn't confirm Neural Engine — tap Retry."
        case .loadFailed:
            "Speech model couldn't start — tap Retry."
        case .invalidResourceSize:
            "The Clear Speech model files are damaged."
        case .invalidTokenizer:
            "The Clear Speech model vocabulary couldn't be read."
        case .invalidModelShape:
            "The Clear Speech model has an unexpected layout."
        case .invalidAudio:
            "Couldn't read the recording."
        case .nonFiniteLogits:
            "The Clear Speech model produced an invalid result."
        case .missingOutput:
            "The Clear Speech model didn't return a result."
        case .decoderLimitReached:
            "Couldn't transcribe that recording. Please try again."
        }
    }
}

/// Transcript formatting mode supported natively by Cohere Transcribe 2.0 Nano's decoder prompt.
public enum CohereNanoTranscriptMode: String, Equatable, Sendable {
    /// `<|verbatim|>` (token 221): keeps fillers ("um", "uh") and spoken self-corrections intact
    /// so downstream Apple AI cleanup has full context to resolve edits accurately.
    case verbatim
    /// `<|clean|>` (token 222): strips disfluencies, fillers, and repeated stutters directly inside
    /// Cohere Nano at zero extra latency — ideal when no AI cleanup pass will run.
    case clean

    public var tokenID: Int32 {
        switch self {
        case .verbatim: 221
        case .clean: 222
        }
    }

    /// Selects `.verbatim` when an AI cleanup pass is expected to process the transcript,
    /// or `.clean` when the transcript will be inserted raw without LLM cleanup (`.off`, Spanish
    /// bypass on English-only `.localCleanup`, uninstalled/ineligible local cleanup, offline without
    /// on-device cleanup fallback, exhausted daily PCC quota without fallback, non-Apple-Intelligence
    /// hardware, or Apple Intelligence disabled).
    public static func recommended(
        for config: DictationConfig,
        isDefinitelyOffline: Bool = ApplePrivateCloudCleaner.isDefinitelyOffline,
        privateCloudAvailability: ApplePrivateCloudAvailability? = nil,
        onDeviceAvailability: AppleOnDeviceAvailability? = nil,
        localCleanupAvailable: Bool? = nil
    ) -> CohereNanoTranscriptMode {
        func isLocalCleanupReady() -> Bool {
            if DictationLanguage.resolved(from: config.language) == .spanish {
                return false
            }
            return localCleanupAvailable ?? (
                LocalCleanupModelStore.installed() != nil
                    && LocalCleanupModelStore.isKeyboardEligible()
                    && !LocalCleanupModelStore.makeLoadGuard().lastLoadWasInterrupted
            )
        }
        func resolvedOnDeviceAvailability() -> AppleOnDeviceAvailability {
            onDeviceAvailability ?? AppleOnDeviceCleaner.availability()
        }

        switch config.provider {
        case .applePrivateCloud:
            let pccAvailability = privateCloudAvailability ?? ApplePrivateCloudCleaner.availability()
            let pccWillBeSkipped: Bool
            if isDefinitelyOffline {
                pccWillBeSkipped = true
            } else {
                switch pccAvailability {
                case .deviceNotEligible, .requiresIOS27, .quotaLimitReached:
                    pccWillBeSkipped = true
                case .systemNotReady:
                    let onDevice = resolvedOnDeviceAvailability()
                    pccWillBeSkipped = (onDevice == .appleIntelligenceNotEnabled
                        || onDevice == .deviceNotEligible)
                case .available:
                    pccWillBeSkipped = false
                }
            }
            guard pccWillBeSkipped else { return .verbatim }
            let onDeviceFallbackWillRun = config.fallbackToAppleOnDeviceCleanup
                && (isLocalCleanupReady() || resolvedOnDeviceAvailability().isAvailable)
            return onDeviceFallbackWillRun ? .verbatim : .clean

        case .localCleanup:
            return isLocalCleanupReady() ? .verbatim : .clean

        case .appleIntelligence:
            return resolvedOnDeviceAvailability().isAvailable ? .verbatim : .clean

        case .chatGPT, .openAIFast:
            guard isDefinitelyOffline else { return .verbatim }
            let onDeviceFallbackWillRun = config.fallbackToAppleOnDeviceCleanup
                && (isLocalCleanupReady() || resolvedOnDeviceAvailability().isAvailable)
            return onDeviceFallbackWillRun ? .verbatim : .clean

        case .off:
            return .clean
        }
    }
}

/// Core ML runtime for the 14-language 35.84 s mixed LUT6/INT8 encoder + external-embedding decoder.
/// Runs strictly on `.cpuAndNeuralEngine` (never `.all` / GPU), memory-maps the `int8` token
/// embedding table (`.mappedIfSafe`), contains ZERO network code and ZERO Core ML package compilation
/// calls, and releases per-chunk KV buffers after every call so idle footprint stays minimal.
///
/// Callers must serialize `transcribe` calls on a single instance.
public final class CohereNanoRuntime: @unchecked Sendable {
    static let tMel = 3584
    static let tEnc = 448
    static let melBins = 128
    static let vocabSize = 16_384
    static let embedDim = 1024
    static let decoderLayers = 4
    static let kvHeads = 4
    static let crossHeads = 8
    static let headDim = 128
    static let maxDecodeTokens = 256
    static let eosTokenID = 3
    /// `[▁, <|startofcontext|>, <|startoftranscript|>, <|pnc|>]`
    static let basePromptPrefix: [Int32] = [13764, 7, 4, 5]
    /// Stops a chunk cleanly if greedy decoding emits the exact same token more than 16 times in a row,
    /// or repeats a 2–4 token n-gram cycle 6 consecutive times.
    static let maxConsecutiveRepeat = 16
    static let maxNGramRepeatCount = 6
    private static let maskNegInf = Float16(-10_000.0)

    private struct BundleMetadata: Decodable {
        let residualScale: Float?
        let tMel: Int?
        let tEnc: Int?
    }

    private let encoder: MLModel
    private let decoder: MLModel
    private let embedTokensData: Data
    private let embedScalesData: Data
    private let ropeCosData: Data
    private let ropeSinData: Data
    private let melFiltersTransposed: [Float]
    private let tokenizer: CohereNanoTokenizer
    private let verbatimTokenID: Int32
    private let cleanTokenID: Int32
    private let residualScale: Float

    public init(installed: CohereNanoModelStore.Installed) throws {
        try Task.checkCancellation()
        let metadataData = try Data(contentsOf: installed.metadata)
        let metadata: BundleMetadata
        do {
            metadata = try JSONDecoder().decode(BundleMetadata.self, from: metadataData)
        } catch {
            throw CohereNanoRuntimeError.invalidModelShape
        }
        if let metaTMel = metadata.tMel, metaTMel != Self.tMel {
            throw CohereNanoRuntimeError.invalidModelShape
        }
        if let metaTEnc = metadata.tEnc, metaTEnc != Self.tEnc {
            throw CohereNanoRuntimeError.invalidModelShape
        }
        let parsedResidualScale = metadata.residualScale ?? 8.0
        guard parsedResidualScale.isFinite, parsedResidualScale > 0 else {
            throw CohereNanoRuntimeError.invalidModelShape
        }
        residualScale = parsedResidualScale

        embedTokensData = try Self.mapFile(
            installed.embedTokens,
            expectedBytes: Self.vocabSize * Self.embedDim
        )
        embedScalesData = try Self.mapFile(
            installed.embedScales,
            expectedBytes: Self.vocabSize * MemoryLayout<Float16>.size
        )
        ropeCosData = try Self.mapFile(
            installed.ropeCos,
            expectedBytes: Self.maxDecodeTokens * Self.headDim * MemoryLayout<Float16>.size
        )
        ropeSinData = try Self.mapFile(
            installed.ropeSin,
            expectedBytes: Self.maxDecodeTokens * Self.headDim * MemoryLayout<Float16>.size
        )
        melFiltersTransposed = try CohereNanoFrontend.loadTransposedMelFilters(from: installed.melFilters)
        tokenizer = try CohereNanoTokenizer(contentsOf: installed.tokenizer, expectedVocabSize: Self.vocabSize)
        let resolvedVerbatim = tokenizer.specialTokenID(for: "<|verbatim|>") ?? CohereNanoTranscriptMode.verbatim.tokenID
        verbatimTokenID = resolvedVerbatim
        cleanTokenID = tokenizer.specialTokenID(for: "<|clean|>") ?? resolvedVerbatim

        try Task.checkCancellation()
        // Load encoder and decoder concurrently on separate `.cpuAndNeuralEngine` configurations
        // (never `.all`: GPU copies spike memory inside the app and keyboard extension).
        // Benchmarked on iPhone Duo: cuts cold Cohere Nano compilation by ~2 s with lower peak delta.
        struct ModelBox: @unchecked Sendable {
            let model: MLModel
        }
        let decoderBox = OSAllocatedUnfairLock<Result<ModelBox, Error>?>(initialState: nil)
        let decoderURL = installed.decoder
        let loadGroup = DispatchGroup()
        loadGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<ModelBox, Error> = autoreleasepool {
                let config = MLModelConfiguration()
                config.computeUnits = .cpuAndNeuralEngine
                do {
                    return .success(ModelBox(model: try MLModel(contentsOf: decoderURL, configuration: config)))
                } catch {
                    return .failure(error)
                }
            }
            decoderBox.withLock { $0 = result }
            loadGroup.leave()
        }

        let encoderResult: Result<ModelBox, Error> = autoreleasepool {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            do {
                return .success(ModelBox(model: try MLModel(contentsOf: installed.encoder, configuration: config)))
            } catch {
                return .failure(error)
            }
        }
        // Always wait for the background decoder load before throwing or returning so no detached
        // Core ML load keeps memory allocated past `init`.
        loadGroup.wait()

        try Task.checkCancellation()
        encoder = try encoderResult.get().model
        guard let resolvedDecoder = decoderBox.withLock({ $0 }) else {
            throw CohereNanoRuntimeError.loadFailed
        }
        decoder = try resolvedDecoder.get().model

        guard Self.matchesShape(encoder, input: "mel", expected: [1, Self.tMel, Self.melBins]),
              Self.matchesShape(encoder, input: "mask_s1", expected: [1, 1, Self.tMel / 2, 1]),
              Self.matchesShape(encoder, input: "mask_s2", expected: [1, 1, Self.tMel / 4, 1]),
              Self.matchesShape(encoder, input: "mask_s3", expected: [1, 1, Self.tMel / 8, 1]),
              Self.matchesShape(decoder, input: "token_embed", expected: [1, 1, Self.embedDim]),
              Self.matchesShape(decoder, input: "cross_k", expected: [Self.decoderLayers, Self.crossHeads, Self.tEnc, Self.headDim]) else {
            throw CohereNanoRuntimeError.invalidModelShape
        }
    }

    static func promptTokens(
        languageTokenID: Int32,
        transcriptMode: CohereNanoTranscriptMode,
        verbatimTokenID: Int32 = CohereNanoTranscriptMode.verbatim.tokenID,
        cleanTokenID: Int32 = CohereNanoTranscriptMode.clean.tokenID
    ) -> [Int32] {
        let modeTokenID: Int32 = switch transcriptMode {
        case .verbatim: verbatimTokenID
        case .clean: cleanTokenID
        }
        return basePromptPrefix + [modeTokenID, languageTokenID]
    }

    public func transcribe(
        audioURL: URL,
        languageTokenID: Int32 = CohereNanoModelStore.autoLanguageTokenID,
        transcriptMode: CohereNanoTranscriptMode = .verbatim
    ) throws -> String {
        let samples = try CohereNanoFrontend.loadAudio16kMono(from: audioURL)
        return try transcribe(
            samples: samples,
            languageTokenID: languageTokenID,
            transcriptMode: transcriptMode
        )
    }

    public func transcribe(
        samples: [Float],
        languageTokenID: Int32 = CohereNanoModelStore.autoLanguageTokenID,
        transcriptMode: CohereNanoTranscriptMode = .verbatim
    ) throws -> String {
        guard !CohereNanoFrontend.isSilent(samples[...]) else { return "" }
        let chunks = CohereNanoFrontend.splitChunks(samples)
        var parts: [String] = []
        parts.reserveCapacity(chunks.count)
        for chunk in chunks {
            try Task.checkCancellation()
            guard !CohereNanoFrontend.isSilent(chunk) else { continue }
            func decode(_ window: ArraySlice<Float>) throws -> String {
                try Task.checkCancellation()
                return try autoreleasepool {
                    try transcribeChunk(
                        window,
                        languageTokenID: languageTokenID,
                        transcriptMode: transcriptMode
                    )
                }
            }
            do {
                let text = try decode(chunk)
                if !text.isEmpty {
                    parts.append(text)
                }
            } catch CohereNanoRuntimeError.decoderLimitReached {
                // First window's KV caches have been released by autoreleasepool. Retry once by
                // splitting at the quietest valley in the middle 40–60% so dense speech recovers
                // cleanly instead of returning a silently truncated fragment.
                try Task.checkCancellation()
                guard chunk.count >= 16_000 else { throw CohereNanoRuntimeError.decoderLimitReached }
                let windows = CohereNanoFrontend.splitChunks(
                    Array(chunk),
                    maxSamples: chunk.count * 3 / 4,
                    searchStart: chunk.count * 2 / 5,
                    searchEnd: chunk.count * 3 / 5
                )
                for window in windows where !CohereNanoFrontend.isSilent(window) {
                    let subText = try decode(window)
                    if !subText.isEmpty {
                        parts.append(subText)
                    }
                }
            }
        }
        return CohereNanoFrontend.joinTranscripts(parts)
    }

    private func encodeChunk(_ samples: ArraySlice<Float>) throws -> (ckArr: MLMultiArray, cvArr: MLMultiArray, validEncLen: Int)? {
        try autoreleasepool {
            let (melF32, validMel) = CohereNanoFrontend.extractMel(
                samples: samples,
                melFiltersTransposed: melFiltersTransposed
            )
            guard validMel > 0 else { return nil }

            let melArr = try MLMultiArray(shape: [1, NSNumber(value: Self.tMel), NSNumber(value: Self.melBins)], dataType: .float16)
            let m1Arr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.tMel / 2), 1], dataType: .float16)
            let m2Arr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.tMel / 4), 1], dataType: .float16)
            let m3Arr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.tMel / 8), 1], dataType: .float16)

            let melPtr = melArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.tMel * Self.melBins)
            let activeMelCount = validMel * Self.melBins
            let totalMelCount = Self.tMel * Self.melBins
            if activeMelCount < totalMelCount {
                memset(
                    melPtr.advanced(by: activeMelCount),
                    0,
                    (totalMelCount - activeMelCount) * MemoryLayout<Float16>.size
                )
            }
            var convertedMel = false
            if activeMelCount > 0 {
                let status: vImage_Error = melF32.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress else { return kvImageNullPointerArgument }
                    var src = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcBase),
                        height: 1,
                        width: vImagePixelCount(activeMelCount),
                        rowBytes: activeMelCount * MemoryLayout<Float>.size
                    )
                    var dst = vImage_Buffer(
                        data: UnsafeMutableRawPointer(melPtr),
                        height: 1,
                        width: vImagePixelCount(activeMelCount),
                        rowBytes: activeMelCount * MemoryLayout<Float16>.size
                    )
                    return vImageConvert_PlanarFtoPlanar16F(&src, &dst, 0)
                }
                convertedMel = (status == kvImageNoError)
            }
            if !convertedMel {
                for i in 0..<activeMelCount {
                    melPtr[i] = Float16(melF32[i])
                }
            }

            let (l1, l2, l3) = CohereNanoFrontend.subsamplingStepLens(validMel)
            Self.fillBinaryMask(m1Arr, count: Self.tMel / 2, valid: l1)
            Self.fillBinaryMask(m2Arr, count: Self.tMel / 4, valid: l2)
            Self.fillBinaryMask(m3Arr, count: Self.tMel / 8, valid: l3)

            let encProvider = try MLDictionaryFeatureProvider(dictionary: [
                "mel": MLFeatureValue(multiArray: melArr),
                "mask_s1": MLFeatureValue(multiArray: m1Arr),
                "mask_s2": MLFeatureValue(multiArray: m2Arr),
                "mask_s3": MLFeatureValue(multiArray: m3Arr),
            ])
            let encOut = try encoder.prediction(from: encProvider)
            guard let srcCK = encOut.featureValue(for: "cross_k")?.multiArrayValue,
                  let srcCV = encOut.featureValue(for: "cross_v")?.multiArrayValue else {
                throw CohereNanoRuntimeError.missingOutput("cross_kv")
            }

            let ckArr = try MLMultiArray(
                shape: [NSNumber(value: Self.decoderLayers), NSNumber(value: Self.crossHeads), NSNumber(value: Self.tEnc), NSNumber(value: Self.headDim)],
                dataType: .float16
            )
            let cvArr = try MLMultiArray(
                shape: [NSNumber(value: Self.decoderLayers), NSNumber(value: Self.crossHeads), NSNumber(value: Self.tEnc), NSNumber(value: Self.headDim)],
                dataType: .float16
            )
            try Self.copyFloat16(from: srcCK, to: ckArr)
            try Self.copyFloat16(from: srcCV, to: cvArr)
            return (ckArr, cvArr, l3)
        }
    }

    private func transcribeChunk(
        _ samples: ArraySlice<Float>,
        languageTokenID: Int32,
        transcriptMode: CohereNanoTranscriptMode
    ) throws -> String {
        // Release all encoder input/output buffers before allocating decoder KV caches (~10 MB peak RAM saved).
        guard let encoded = try encodeChunk(samples) else { return "" }
        let ckArr = encoded.ckArr
        let cvArr = encoded.cvArr
        let l3 = encoded.validEncLen

        let cbArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.tEnc)], dataType: .float16)
        let cbPtr = cbArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.tEnc)
        for i in 0..<Self.tEnc {
            cbPtr[i] = i < l3 ? Float16(0.0) : Self.maskNegInf
        }

        let skArr = try MLMultiArray(
            shape: [NSNumber(value: Self.decoderLayers), NSNumber(value: Self.kvHeads), NSNumber(value: Self.maxDecodeTokens), NSNumber(value: Self.headDim)],
            dataType: .float16
        )
        let svArr = try MLMultiArray(
            shape: [NSNumber(value: Self.decoderLayers), NSNumber(value: Self.kvHeads), NSNumber(value: Self.maxDecodeTokens), NSNumber(value: Self.headDim)],
            dataType: .float16
        )
        let cacheCount = Self.decoderLayers * Self.kvHeads * Self.maxDecodeTokens * Self.headDim
        let skPtr = skArr.dataPointer.bindMemory(to: Float16.self, capacity: cacheCount)
        let svPtr = svArr.dataPointer.bindMemory(to: Float16.self, capacity: cacheCount)
        memset(skPtr, 0, cacheCount * MemoryLayout<Float16>.size)
        memset(svPtr, 0, cacheCount * MemoryLayout<Float16>.size)

        let tokEmbArr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.embedDim)], dataType: .float16)
        let cosArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        let sinArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        let sbArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.maxDecodeTokens + 1)], dataType: .float16)

        let tokEmbPtr = tokEmbArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.embedDim)
        let cosPtr = cosArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.headDim)
        let sinPtr = sinArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.headDim)
        let sbPtr = sbArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.maxDecodeTokens + 1)

        let decProvider = try MLDictionaryFeatureProvider(dictionary: [
            "token_embed": MLFeatureValue(multiArray: tokEmbArr),
            "rope_cos": MLFeatureValue(multiArray: cosArr),
            "rope_sin": MLFeatureValue(multiArray: sinArr),
            "self_k_cache": MLFeatureValue(multiArray: skArr),
            "self_v_cache": MLFeatureValue(multiArray: svArr),
            "self_attn_bias": MLFeatureValue(multiArray: sbArr),
            "cross_k": MLFeatureValue(multiArray: ckArr),
            "cross_v": MLFeatureValue(multiArray: cvArr),
            "cross_attn_bias": MLFeatureValue(multiArray: cbArr),
        ])
        var logitsScratch = [Float](repeating: 0, count: Self.vocabSize)
        var embedScratch = [Float](repeating: 0, count: Self.embedDim)

        // Pre-allocate reusable decoder output backings so Core ML avoids allocating ~300
        // output MLMultiArrays per clip across the autoregressive decode loop.
        var decoderPredOptions: MLPredictionOptions? = makeDecoderPredictionOptions()

        // Pre-fill self-attention bias once with maskNegInf and unmask one past slot per decode step.
        for i in 0..<Self.maxDecodeTokens {
            sbPtr[i] = Self.maskNegInf
        }
        sbPtr[Self.maxDecodeTokens] = Float16(0.0)

        func runStep(tokenID: Int, step: Int, computeNextToken: Bool) throws -> Int? {
            try Task.checkCancellation()
            guard tokenID >= 0 && tokenID < Self.vocabSize else {
                throw CohereNanoRuntimeError.nonFiniteLogits
            }
            return try autoreleasepool {
                fillTokenEmbedding(tokenID: tokenID, into: tokEmbPtr, scratch: &embedScratch)
                let ropeByteOffset = step * Self.headDim * MemoryLayout<Float16>.size
                let ropeBytes = Self.headDim * MemoryLayout<Float16>.size
                _ = ropeCosData.withUnsafeBytes { raw in
                    memcpy(cosPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                }
                _ = ropeSinData.withUnsafeBytes { raw in
                    memcpy(sinPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
                }
                if step > 0 {
                    sbPtr[step - 1] = Float16(0.0)
                }

                let decOut: any MLFeatureProvider
                if let options = decoderPredOptions {
                    do {
                        decOut = try decoder.prediction(from: decProvider, options: options)
                    } catch {
                        // Fall back cleanly if Core ML rejects custom outputBackings on this hardware/OS.
                        decoderPredOptions = nil
                        decOut = try decoder.prediction(from: decProvider)
                    }
                } else {
                    decOut = try decoder.prediction(from: decProvider)
                }
                guard let nkArr = decOut.featureValue(for: "new_k")?.multiArrayValue,
                      let nvArr = decOut.featureValue(for: "new_v")?.multiArrayValue,
                      let logits = decOut.featureValue(for: "logits")?.multiArrayValue else {
                    throw CohereNanoRuntimeError.missingOutput("decoder")
                }
                try Self.scatterSelfKV(from: nkArr, into: skPtr, step: step)
                try Self.scatterSelfKV(from: nvArr, into: svPtr, step: step)
                guard computeNextToken else { return nil }
                return try Self.argmaxFinite(logits, scratch: &logitsScratch)
            }
        }

        let prompt = Self.promptTokens(
            languageTokenID: languageTokenID,
            transcriptMode: transcriptMode,
            verbatimTokenID: verbatimTokenID,
            cleanTokenID: cleanTokenID
        )
        var initialNextToken: Int?
        for (step, tokenID) in prompt.enumerated() {
            let isLastPrompt = (step == prompt.count - 1)
            initialNextToken = try runStep(tokenID: Int(tokenID), step: step, computeNextToken: isLastPrompt)
        }
        guard var nextToken = initialNextToken else { return "" }

        var generated: [Int] = []
        generated.reserveCapacity(64)
        var step = prompt.count
        var prevToken = -1
        var repeatCount = 0

        var hitTokenLimit = false
        while nextToken != Self.eosTokenID {
            if nextToken == prevToken {
                repeatCount += 1
                if repeatCount > Self.maxConsecutiveRepeat {
                    // Trim the runaway duplicate hallucination tail before stopping.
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
            generated.append(nextToken)
            if let trimCount = Self.detectNGramLoopTail(in: generated) {
                generated.removeLast(trimCount)
                break
            }
            guard step < Self.maxDecodeTokens else {
                hitTokenLimit = true
                break
            }
            guard let candidate = try runStep(tokenID: nextToken, step: step, computeNextToken: true) else { break }
            nextToken = candidate
            step += 1
        }
        // Exhausting all 256 decoder positions without reaching EOS means the utterance was truncated.
        guard !hitTokenLimit else { throw CohereNanoRuntimeError.decoderLimitReached }
        return tokenizer.decode(generated)
    }

    /// Detects runaway periodic 2–4 token loops repeating `maxNGramRepeatCount` consecutive times
    /// at the tail of `tokens`, returning how many duplicate tail tokens to trim (preserving 1 copy).
    static func detectNGramLoopTail(in tokens: [Int]) -> Int? {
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

    /// Reads one 1,024-byte row from the mmap'd `int8` table, dequantizes it with its `fp16`
    /// scale, and applies the bundle's `residualScale` before feeding the scaled decoder graph.
    private func fillTokenEmbedding(tokenID: Int, into dest: UnsafeMutablePointer<Float16>, scratch: inout [Float]) {
        var scale: Float = embedScalesData.withUnsafeBytes { raw in
            Float(raw.bindMemory(to: Float16.self)[tokenID])
        } * residualScale
        embedTokensData.withUnsafeBytes { raw in
            let row = raw.baseAddress!
                .advanced(by: tokenID * Self.embedDim)
                .assumingMemoryBound(to: Int8.self)
            let count = Self.embedDim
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

    private static func fillBinaryMask(_ array: MLMultiArray, count: Int, valid: Int) {
        let ptr = array.dataPointer.bindMemory(to: Float16.self, capacity: count)
        for i in 0..<count {
            ptr[i] = i < valid ? Float16(1.0) : Float16(0.0)
        }
    }

    private static func isCompact(_ array: MLMultiArray) -> Bool {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard shape.count == strides.count else { return false }
        var expected = 1
        for i in stride(from: shape.count - 1, through: 0, by: -1) {
            if shape[i] > 1 && strides[i] != expected { return false }
            expected *= shape[i]
        }
        return true
    }

    private static func stridedCapacity(_ shape: [Int], _ strides: [Int]) -> Int {
        guard shape.count == strides.count, !shape.isEmpty else { return 0 }
        var maxIndex = 0
        for i in 0..<shape.count where shape[i] > 0 {
            maxIndex += (shape[i] - 1) * strides[i]
        }
        return maxIndex + 1
    }

    private static func copyFloat16(from src: MLMultiArray, to dst: MLMultiArray) throws {
        let srcShape = src.shape.map(\.intValue)
        let dstShape = dst.shape.map(\.intValue)
        let s = src.strides.map(\.intValue)
        let dStrides = dst.strides.map(\.intValue)
        guard srcShape == [decoderLayers, crossHeads, tEnc, headDim],
              dstShape == srcShape,
              s.count == 4,
              dStrides.count == 4 else {
            throw CohereNanoRuntimeError.invalidModelShape
        }

        let dstSpan = stridedCapacity(dstShape, dStrides)
        let dstPtr = dst.dataPointer.bindMemory(to: Float16.self, capacity: dstSpan)
        if src.dataType == .float16 && isCompact(src) && isCompact(dst) {
            memcpy(dstPtr, src.dataPointer, dst.count * MemoryLayout<Float16>.size)
            return
        }

        let srcSpan = stridedCapacity(srcShape, s)
        switch src.dataType {
        case .float16:
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: srcSpan)
            for l in 0..<decoderLayers {
                for h in 0..<crossHeads {
                    for t in 0..<tEnc {
                        let sBase = l * s[0] + h * s[1] + t * s[2]
                        let dBase = l * dStrides[0] + h * dStrides[1] + t * dStrides[2]
                        for d in 0..<headDim {
                            dstPtr[dBase + d * dStrides[3]] = srcPtr[sBase + d * s[3]]
                        }
                    }
                }
            }
        case .float32:
            let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: srcSpan)
            for l in 0..<decoderLayers {
                for h in 0..<crossHeads {
                    for t in 0..<tEnc {
                        let sBase = l * s[0] + h * s[1] + t * s[2]
                        let dBase = l * dStrides[0] + h * dStrides[1] + t * dStrides[2]
                        for d in 0..<headDim {
                            dstPtr[dBase + d * dStrides[3]] = Float16(srcPtr[sBase + d * s[3]])
                        }
                    }
                }
            }
        default:
            throw CohereNanoRuntimeError.invalidModelShape
        }
    }

    private func makeDecoderPredictionOptions() -> MLPredictionOptions? {
        let outputs = decoder.modelDescription.outputDescriptionsByName
        guard let nkDesc = outputs["new_k"]?.multiArrayConstraint,
              let nvDesc = outputs["new_v"]?.multiArrayConstraint,
              let logitsDesc = outputs["logits"]?.multiArrayConstraint else {
            return nil
        }
        let kvShape: [NSNumber] = [
            NSNumber(value: Self.decoderLayers),
            NSNumber(value: Self.kvHeads),
            1,
            NSNumber(value: Self.headDim),
        ]
        let logitsShape: [NSNumber] = logitsDesc.shape.isEmpty
            ? [1, 1, NSNumber(value: Self.vocabSize)]
            : logitsDesc.shape
        guard let nkBacking = try? MLMultiArray(shape: kvShape, dataType: nkDesc.dataType),
              let nvBacking = try? MLMultiArray(shape: kvShape, dataType: nvDesc.dataType),
              let logitsBacking = try? MLMultiArray(shape: logitsShape, dataType: logitsDesc.dataType) else {
            return nil
        }
        let options = MLPredictionOptions()
        options.outputBackings = [
            "new_k": nkBacking,
            "new_v": nvBacking,
            "logits": logitsBacking,
        ]
        return options
    }

    private static func scatterSelfKV(from src: MLMultiArray, into dst: UnsafeMutablePointer<Float16>, step: Int) throws {
        let shape = src.shape
        let strides = src.strides
        guard shape.count == 4,
              strides.count == 4,
              shape[0].intValue == decoderLayers,
              shape[1].intValue == kvHeads,
              shape[2].intValue == 1,
              shape[3].intValue == headDim else {
            throw CohereNanoRuntimeError.invalidModelShape
        }

        let s0 = strides[0].intValue
        let s1 = strides[1].intValue
        let s3 = strides[3].intValue
        let rowBytes = headDim * MemoryLayout<Float16>.size
        let layerHeads = decoderLayers * kvHeads
        // Zero-allocation compact check: (layers, kvHeads, 1, headDim) with standard row-major strides.
        if src.dataType == .float16,
           s3 == 1,
           s1 == headDim,
           s0 == kvHeads * headDim {
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: layerHeads * headDim)
            for lh in 0..<layerHeads {
                memcpy(dst + (lh * maxDecodeTokens + step) * headDim, srcPtr + lh * headDim, rowBytes)
            }
            return
        }

        let srcSpan = (decoderLayers - 1) * s0 + (kvHeads - 1) * s1 + (headDim - 1) * s3 + 1
        switch src.dataType {
        case .float16:
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: srcSpan)
            for l in 0..<decoderLayers {
                for h in 0..<kvHeads {
                    let lh = l * kvHeads + h
                    let dstRow = dst + (lh * maxDecodeTokens + step) * headDim
                    let base = l * s0 + h * s1
                    for d in 0..<headDim {
                        dstRow[d] = srcPtr[base + d * s3]
                    }
                }
            }
        case .float32:
            let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: srcSpan)
            for l in 0..<decoderLayers {
                for h in 0..<kvHeads {
                    let lh = l * kvHeads + h
                    let dstRow = dst + (lh * maxDecodeTokens + step) * headDim
                    let base = l * s0 + h * s1
                    for d in 0..<headDim {
                        dstRow[d] = Float16(srcPtr[base + d * s3])
                    }
                }
            }
        default:
            throw CohereNanoRuntimeError.invalidModelShape
        }
    }

    static func argmaxFinite(_ logits: MLMultiArray, scratch: inout [Float]) throws -> Int {
        let shape = logits.shape
        guard let lastDim = shape.last else {
            throw CohereNanoRuntimeError.invalidModelShape
        }
        let n = lastDim.intValue
        guard n == Self.vocabSize else {
            throw CohereNanoRuntimeError.invalidModelShape
        }
        for i in 0..<(shape.count - 1) where shape[i].intValue != 1 {
            throw CohereNanoRuntimeError.invalidModelShape
        }
        let stride = logits.strides.last?.intValue ?? 1
        guard stride > 0 else { throw CohereNanoRuntimeError.invalidModelShape }
        let span = (n - 1) * stride + 1

        if logits.dataType == .float16 {
            if stride == 1 {
                if scratch.count != n {
                    scratch = [Float](repeating: 0, count: n)
                }
                let convertStatus: vImage_Error = scratch.withUnsafeMutableBytes { dstRaw in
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
                if convertStatus == kvImageNoError {
                    // Any NaN or ±Inf in Float16 propagates to a non-finite Float32 sum;
                    // max finite sum is 16,384 * 65,504 (~1.07e9), which can never overflow Float32.
                    var sum: Float = 0
                    vDSP_sve(scratch, 1, &sum, vDSP_Length(n))
                    guard sum.isFinite else { throw CohereNanoRuntimeError.nonFiniteLogits }
                    var maxVal: Float = 0
                    var maxIdx: vDSP_Length = 0
                    vDSP_maxvi(scratch, 1, &maxVal, &maxIdx, vDSP_Length(n))
                    return Int(maxIdx)
                }
            }

            var bestIdx = 0
            var bestVal = -Float.infinity
            let ptr = logits.dataPointer.bindMemory(to: Float16.self, capacity: span)
            for i in 0..<n {
                let v = Float(ptr[i * stride])
                guard v.isFinite else { throw CohereNanoRuntimeError.nonFiniteLogits }
                if v > bestVal {
                    bestVal = v
                    bestIdx = i
                }
            }
            return bestIdx
        }
        if logits.dataType == .float32 {
            var bestIdx = 0
            var bestVal = -Float.infinity
            let ptr = logits.dataPointer.bindMemory(to: Float.self, capacity: span)
            for i in 0..<n {
                let v = ptr[i * stride]
                guard v.isFinite else { throw CohereNanoRuntimeError.nonFiniteLogits }
                if v > bestVal {
                    bestVal = v
                    bestIdx = i
                }
            }
            return bestIdx
        }
        throw CohereNanoRuntimeError.invalidModelShape
    }

    private static func mapFile(_ url: URL, expectedBytes: Int) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == expectedBytes else {
            throw CohereNanoRuntimeError.invalidResourceSize(url.lastPathComponent)
        }
        return data
    }

    private static func matchesShape(_ model: MLModel, input name: String, expected: [Int]) -> Bool {
        guard let shape = model.modelDescription.inputDescriptionsByName[name]?.multiArrayConstraint?.shape else {
            return false
        }
        return shape.map(\.intValue) == expected
    }
}
