import Accelerate
import Foundation

/// Pure, bounded-memory live audio chunker for overlapped on-device Cohere Nano transcription.
///
/// Short and medium dictations (`< minChunkSamples`, keyboard default `20 s`) never emit a mid-recording
/// chunk so single-window accuracy is 100% unchanged. For long dictations (`>= minChunkSamples`), once
/// the speaker hits a genuine natural silence pause (`>= 400 ms` below an adaptive speech-relative floor),
/// or at the lowest-RMS 100 ms valley before the `30 s` preventive limit, completed audio is emitted so
/// Cohere Nano can transcribe earlier chunks while the user keeps speaking — cutting post-Done
/// wait to just the final tail and allowing recordings longer than 35 s to stay on Cohere Nano.
public struct CohereNanoLiveChunker: Sendable {
    public static let defaultMinChunkSamples = 12 * 16_000      // 12.0 s (library default)
    /// Accuracy-first keyboard live-chunking minimum duration (20.0 s): keeps single-pass accuracy
    /// intact on typical 12–20 s dictations while overlapping longer speech.
    public static let keyboardMinChunkSamples = 20 * 16_000     // 20.0 s
    public static let defaultForceSplitSamples = CohereNanoFrontend.maxChunkSamples // 30.0 s
    public static let defaultForceSearchStart = 24 * 16_000     // 24.0 s
    public static let defaultPauseRMSThreshold: Float = 0.006   // Quiet pause ceiling
    public static let defaultPauseConsecutiveBlocks = 4         // 4 × 100 ms = 400 ms natural sentence pause
    public static let defaultBlockSamples = 1_600               // 100 ms at 16 kHz
    /// Max length (0.50 s at 16 kHz) of a residual post-pause breath tail suppressed during transcription flush.
    public static let maxDiscardableTailSamples = 8_000

    public let minChunkSamples: Int
    public let forceSplitSamples: Int
    public let forceSearchStart: Int
    public let pauseRMSThreshold: Float
    public let pauseConsecutiveBlocks: Int
    public let blockSamples: Int

    private var pendingPCM16: [Int16] = []
    private var quietSampleRun: Int = 0
    private var quietRunStartSample: Int = 0
    private var totalEmittedChunks: Int = 0
    private var speechEnvelopeRMS: Float = 0
    private var inTrailingPause = false

    /// Adaptive pause floor scaled to the speaker's smoothed speech level so quiet speakers
    /// (RMS ~0.001–0.004) are never treated as continuous silence and split mid-word.
    private var effectivePauseThreshold: Float {
        guard speechEnvelopeRMS > 0 else { return pauseRMSThreshold }
        return min(pauseRMSThreshold, max(0.0002, speechEnvelopeRMS * 0.14))
    }

    public init(
        minChunkSamples: Int = defaultMinChunkSamples,
        forceSplitSamples: Int = defaultForceSplitSamples,
        forceSearchStart: Int = defaultForceSearchStart,
        pauseRMSThreshold: Float = defaultPauseRMSThreshold,
        pauseConsecutiveBlocks: Int = defaultPauseConsecutiveBlocks,
        blockSamples: Int = defaultBlockSamples
    ) {
        let safeBlock = max(1, blockSamples)
        self.blockSamples = safeBlock
        self.minChunkSamples = max(safeBlock, minChunkSamples)
        self.forceSplitSamples = max(self.minChunkSamples, forceSplitSamples)
        self.forceSearchStart = min(self.forceSplitSamples, max(0, forceSearchStart))
        self.pauseRMSThreshold = pauseRMSThreshold
        self.pauseConsecutiveBlocks = max(1, pauseConsecutiveBlocks)
        self.pendingPCM16.reserveCapacity(self.forceSplitSamples + safeBlock * 2)
    }

    public var pendingSampleCount: Int { pendingPCM16.count }
    public var emittedChunkCount: Int { totalEmittedChunks }

    /// Appends raw little-endian 16-bit mono PCM bytes (16 kHz) and returns zero or more
    /// finalized `[Float]` audio chunks ready for background transcription.
    public mutating func append(pcm16Data: Data) -> [[Float]] {
        let sampleCount = pcm16Data.count / 2
        guard sampleCount > 0 else { return [] }

        let prevCount = pendingPCM16.count
        pendingPCM16.reserveCapacity(prevCount + sampleCount)
        pcm16Data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            if Int(bitPattern: base) % MemoryLayout<Int16>.alignment == 0 {
                let ptr = base.assumingMemoryBound(to: Int16.self)
                // Little-endian on Apple silicon; normalize cleanly via Int16(littleEndian:).
                for i in 0..<sampleCount {
                    pendingPCM16.append(Int16(littleEndian: ptr[i]))
                }
            } else {
                for i in 0..<sampleCount {
                    let v = Int16(littleEndian: base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                    pendingPCM16.append(v)
                }
            }
        }

        // Update natural-pause tracker using an adaptive speech-relative threshold so quiet speakers
        // (RMS ~0.001–0.004) are never falsely treated as continuous silence and mid-word split at
        // minChunkSamples, while a brief transient click cannot permanently bias the threshold.
        let newSliceRMS = Self.computeRMS(pendingPCM16[prevCount..<pendingPCM16.count])
        if newSliceRMS >= 0.0004 {
            if speechEnvelopeRMS == 0 {
                speechEnvelopeRMS = newSliceRMS
            } else if newSliceRMS > speechEnvelopeRMS {
                speechEnvelopeRMS = speechEnvelopeRMS * 0.75 + newSliceRMS * 0.25
            } else if newSliceRMS > speechEnvelopeRMS * 0.45 {
                speechEnvelopeRMS = speechEnvelopeRMS * 0.97 + newSliceRMS * 0.03
            }
        }
        let requiredQuietSamples = pauseConsecutiveBlocks * blockSamples
        if newSliceRMS < effectivePauseThreshold {
            if quietSampleRun == 0 {
                quietRunStartSample = prevCount
            }
            quietSampleRun += sampleCount
        } else {
            quietSampleRun = 0
            quietRunStartSample = pendingPCM16.count
            inTrailingPause = false
        }

        var emitted: [[Float]] = []

        // 1. Natural speech pause after minimum duration: split cleanly in the middle of the silence,
        //    clamped below `forceSplitSamples` so oversized single appends never exceed the window cap.
        if pendingPCM16.count >= minChunkSamples, quietSampleRun >= requiredQuietSamples {
            let maxSplit = min(pendingPCM16.count, forceSplitSamples)
            let splitPoint = min(
                maxSplit,
                max(minChunkSamples, (quietRunStartSample + pendingPCM16.count) / 2)
            )
            if let chunk = popChunk(upTo: splitPoint) {
                emitted.append(chunk)
                inTrailingPause = splitPoint >= quietRunStartSample
            }
            quietSampleRun = 0
            quietRunStartSample = 0
        }

        // 2. Hard safety ceiling before Cohere Nano's 35 s window: split at lowest-RMS valley.
        while pendingPCM16.count >= forceSplitSamples {
            let splitPoint = findLowestRMSPoint(in: forceSearchStart..<forceSplitSamples)
            if let chunk = popChunk(upTo: splitPoint) {
                emitted.append(chunk)
                inTrailingPause = false
            } else {
                break
            }
            quietSampleRun = 0
            quietRunStartSample = 0
        }

        return emitted
    }

    /// Flushes remaining buffered audio for transcription, suppressing only a brief (`<= 500 ms`)
    /// low-energy residual breath tail left over right after a natural-pause chunk split so Cohere
    /// Nano never hallucinates phantom trailing words (e.g. `"Thank you."`, `"Yeah."`, `"MM"`).
    /// Keeps `flushTail()` lossless for callers that need all buffered samples.
    public mutating func flushTranscriptionTail() -> [Float] {
        guard !pendingPCM16.isEmpty else { return [] }
        let tailCount = pendingPCM16.count
        let suppressibleTail: Bool
        if inTrailingPause, totalEmittedChunks > 0, tailCount <= Self.maxDiscardableTailSamples {
            let tailRMS = Self.computeRMS(pendingPCM16[...])
            let tailCeiling = min(Float(0.003), max(Float(0.0008), speechEnvelopeRMS * 0.15))
            suppressibleTail = tailRMS < tailCeiling
        } else {
            suppressibleTail = false
        }
        let tail = flushTail()
        return suppressibleTail ? [] : tail
    }

    /// Flushes any remaining buffered audio as the final tail chunk and resets internal state.
    public mutating func flushTail() -> [Float] {
        inTrailingPause = false
        speechEnvelopeRMS = 0
        guard !pendingPCM16.isEmpty else { return [] }
        let floats = Self.convertToFloat32(pendingPCM16[...])
        pendingPCM16.removeAll(keepingCapacity: false)
        quietSampleRun = 0
        quietRunStartSample = 0
        return floats
    }

    public mutating func reset() {
        pendingPCM16.removeAll(keepingCapacity: false)
        quietSampleRun = 0
        quietRunStartSample = 0
        totalEmittedChunks = 0
        speechEnvelopeRMS = 0
        inTrailingPause = false
    }

    private mutating func popChunk(upTo splitPoint: Int) -> [Float]? {
        guard splitPoint > 0, splitPoint <= pendingPCM16.count else { return nil }
        let floats = Self.convertToFloat32(pendingPCM16[0..<splitPoint])
        if splitPoint == pendingPCM16.count {
            pendingPCM16.removeAll(keepingCapacity: true)
        } else {
            pendingPCM16.removeFirst(splitPoint)
        }
        totalEmittedChunks += 1
        return floats
    }

    private func findLowestRMSPoint(in range: Range<Int>) -> Int {
        let clampedStart = max(0, min(range.lowerBound, pendingPCM16.count))
        let clampedEnd = max(clampedStart, min(range.upperBound, pendingPCM16.count))
        let window = min(blockSamples, clampedEnd - clampedStart)
        guard window > 0, clampedEnd - clampedStart >= window else {
            return clampedEnd
        }
        let stride = max(1, window / 4)
        let halfWindow = window / 2
        var bestPos = clampedEnd
        var bestEnergy = Float.infinity
        var pos = clampedStart
        while pos + window <= clampedEnd {
            let rms = Self.computeRMS(pendingPCM16[pos..<(pos + window)])
            if rms < bestEnergy {
                bestEnergy = rms
                bestPos = pos + halfWindow
            }
            pos += stride
        }
        return bestPos
    }

    private static func convertToFloat32(_ slice: ArraySlice<Int16>) -> [Float] {
        let count = slice.count
        guard count > 0 else { return [] }
        var output = [Float](repeating: 0, count: count)
        var scale: Float = 1.0 / 32768.0
        slice.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else { return }
            output.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                vDSP_vflt16(srcBase, 1, dstBase, 1, vDSP_Length(count))
                vDSP_vsmul(dstBase, 1, &scale, dstBase, 1, vDSP_Length(count))
            }
        }
        return output
    }

    private static func computeRMS(_ slice: ArraySlice<Int16>) -> Float {
        let count = slice.count
        guard count > 0 else { return 0 }
        // Fast fixed-size chunked vDSP conversion to avoid large allocations during energy checks.
        let chunkLimit = 4096
        var scratch = [Float](repeating: 0, count: min(count, chunkLimit))
        var sumSq: Float = 0
        slice.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            var offset = 0
            while offset < count {
                let n = min(chunkLimit, count - offset)
                scratch.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    vDSP_vflt16(base + offset, 1, dstBase, 1, vDSP_Length(n))
                    var partialSq: Float = 0
                    vDSP_svesq(dstBase, 1, &partialSq, vDSP_Length(n))
                    sumSq += partialSq
                }
                offset += n
            }
        }
        let rmsInt16 = sqrt(sumSq / Float(count))
        return rmsInt16 / 32768.0
    }
}
