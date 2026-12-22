// Adapted from Hex (https://github.com/anomalyco/hex)
// Copyright (c) 2026 Christopher Langton — MIT License.
// See THIRD_PARTY_NOTICES.md for full license terms.

import Accelerate
import AVFoundation
import Foundation

/// Pure-Swift audio loader, silence gate, chunk splitter, Accelerate `vDSP` log-mel frontend,
/// and SentencePiece/BPE token decoder for `CohereNanoRuntime`. Contains zero network code and
/// zero Core ML compilation calls so it is safe inside `ClearDictationKeyboard.appex`.
public enum CohereNanoFrontend {
    public static let sampleRate: Double = 16_000
    public static let nFFT = 512
    public static let winLength = 400
    public static let hopLength = 160
    public static let nFreqs = 257
    public static let nMels = 128
    public static let maxMelFrames = 3584
    public static let preEmphasis: Float = 0.97
    public static let logGuard: Float = pow(2.0, -24.0)
    public static let normEps: Float = 1e-5

    /// 30.0 s at 16 kHz: stays well below the encoder's 35.84 s cap so dense fast speech fits inside
    /// the 256-token decoder budget without triggering midpoint retries.
    public static let maxChunkSamples = 30 * 16_000
    /// Lowest-RMS split search window: last 6 seconds (`[24.0 s, 29.9 s]`) inside each oversized chunk.
    public static let splitSearchStart = 24 * 16_000
    public static let splitSearchEnd = maxChunkSamples - splitWindowSamples
    public static let splitWindowSamples = 1_600
    public static let splitStrideSamples = 400
    /// Minimum RMS energy (−80 dBFS) below which audio is treated as silence.
    public static let silenceRMSThreshold: Float = 1e-4

    private static let hannWindow: [Float] = {
        var win = [Float](repeating: 0, count: nFFT)
        let offset = (nFFT - winLength) / 2 // 56
        for i in 0..<winLength {
            win[offset + i] = 0.5 * (1.0 - cos(2.0 * Float.pi * Float(i) / Float(winLength - 1)))
        }
        return win
    }()

    private static let fftLog2N = vDSP_Length(9) // 2^9 = 512
    nonisolated(unsafe) private static let sharedFFTSetup: FFTSetup? = vDSP_create_fftsetup(
        fftLog2N,
        FFTRadix(kFFTRadix2)
    )

    /// Fast-path loader for standard 16 kHz (or 8 kHz Bluetooth HFP) mono 16-bit little-endian PCM WAV
    /// files produced by `AudioWAVWriter`: avoids `AVAudioFile` + `AVAudioConverter` overhead via
    /// Accelerate `vDSP_vflt16` (with smooth Catmull-Rom 2x upsampling for 8 kHz HFP).
    private static func loadPCM16WAV16kMonoFastPath(from url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count >= 44 else {
            return nil
        }

        return data.withUnsafeBytes { raw -> [Float]? in
            guard let base = raw.baseAddress else { return nil }
            let total = raw.count

            func readU16(_ offset: Int) -> UInt16 {
                UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            }
            func readU32(_ offset: Int) -> UInt32 {
                UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            func tagMatches(_ offset: Int, _ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
                raw[offset] == a && raw[offset + 1] == b && raw[offset + 2] == c && raw[offset + 3] == d
            }

            // "RIFF" ... "WAVE"
            guard tagMatches(0, 0x52, 0x49, 0x46, 0x46),
                  tagMatches(8, 0x57, 0x41, 0x56, 0x45) else {
                return nil
            }

            var offset = 12
            var formatValid = false
            var fileRate: UInt32 = 0
            var dataRange: Range<Int>?

            while offset + 8 <= total {
                let chunkSize = Int(readU32(offset + 4))
                let chunkStart = offset + 8
                let chunkEnd = chunkStart + chunkSize
                guard chunkSize >= 0, chunkEnd <= total else { return nil }

                if tagMatches(offset, 0x66, 0x6D, 0x74, 0x20), chunkSize >= 16 {
                    // "fmt ": PCM (1), mono (1), 16000 Hz or 8000 Hz (Bluetooth HFP), 16-bit
                    let audioFormat = readU16(chunkStart)
                    let channels = readU16(chunkStart + 2)
                    let rate = readU32(chunkStart + 4)
                    let bitsPerSample = readU16(chunkStart + 14)
                    let supportedRate = (rate == UInt32(sampleRate) || rate == 8_000)
                    formatValid = (audioFormat == 1 && channels == 1 && supportedRate && bitsPerSample == 16)
                    if !formatValid { return nil }
                    fileRate = rate
                } else if tagMatches(offset, 0x64, 0x61, 0x74, 0x61) {
                    // "data"
                    dataRange = chunkStart..<chunkEnd
                    if formatValid { break }
                }

                // RIFF chunks are word-aligned (padded by 1 byte if odd size).
                offset = chunkEnd + (chunkSize & 1)
            }

            guard formatValid, let range = dataRange else { return nil }
            let byteCount = range.count
            if byteCount == 0 { return [] }
            guard byteCount % 2 == 0 else { return nil }
            let sampleCount = byteCount / 2
            guard sampleCount < 32_000_000 else { return nil }

            let pcmAddress = base.advanced(by: range.lowerBound)
            // vDSP_vflt16 requires 2-byte aligned Int16 pointer (standard 44-byte WAV header is 4-byte aligned).
            guard Int(bitPattern: pcmAddress) % MemoryLayout<Int16>.alignment == 0 else {
                return nil
            }

            var samples = [Float](repeating: 0, count: sampleCount)
            var scale: Float = 1.0 / 32768.0
            let int16Ptr = pcmAddress.assumingMemoryBound(to: Int16.self)
            samples.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                vDSP_vflt16(int16Ptr, 1, dstBase, 1, vDSP_Length(sampleCount))
                vDSP_vsmul(dstBase, 1, &scale, dstBase, 1, vDSP_Length(sampleCount))
            }
            if fileRate == 8_000 {
                return upsample2xCubic(samples)
            }
            return samples
        }
    }

    /// Smooth 4-tap Catmull-Rom cubic 2x upsampler (e.g. 8 kHz Bluetooth HFP -> 16 kHz).
    static func upsample2xCubic(_ input: [Float]) -> [Float] {
        let n = input.count
        guard n > 0 else { return [] }
        if n == 1 { return [input[0], input[0]] }
        var out = [Float](repeating: 0, count: n * 2)
        for i in 0..<n {
            let s0 = input[max(0, i - 1)]
            let s1 = input[i]
            let s2 = input[min(n - 1, i + 1)]
            let s3 = input[min(n - 1, i + 2)]
            out[i * 2] = s1
            // Catmull-Rom at t = 0.5: (-s0 + 9*s1 + 9*s2 - s3) / 16
            let mid = (-s0 + 9.0 * s1 + 9.0 * s2 - s3) * 0.0625
            out[i * 2 + 1] = max(-1.0, min(1.0, mid))
        }
        return out
    }

    /// Resamples raw little-endian mono Int16 PCM data (e.g. 8 kHz Bluetooth HFP) to 16 kHz Int16 PCM
    /// so live streaming chunkers can keep running Cohere Nano without dropping to batch fallback.
    public static func resamplePCM16To16k(_ pcm16Data: Data, fromSampleRate: Double) -> Data? {
        guard fromSampleRate.isFinite, fromSampleRate >= 1_000, fromSampleRate <= 192_000 else {
            return nil
        }
        let sampleCount = pcm16Data.count / 2
        guard sampleCount > 0 else { return Data() }
        if abs(fromSampleRate - sampleRate) < 1.0 {
            return pcm16Data
        }

        var src = [Float](repeating: 0, count: sampleCount)
        pcm16Data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<sampleCount {
                let s = Int16(littleEndian: base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                src[i] = Float(s) / 32768.0
            }
        }

        let resampled: [Float]
        if abs(fromSampleRate - 8_000) < 1.0 {
            resampled = upsample2xCubic(src)
        } else {
            let ratio = sampleRate / fromSampleRate
            let outCount = max(1, Int((Double(sampleCount) * ratio).rounded()))
            var out = [Float](repeating: 0, count: outCount)
            let invRatio = fromSampleRate / sampleRate
            for i in 0..<outCount {
                let pos = Double(i) * invRatio
                let idx = min(sampleCount - 1, Int(pos))
                let nextIdx = min(sampleCount - 1, idx + 1)
                let frac = Float(pos - Double(idx))
                out[i] = src[idx] + (src[nextIdx] - src[idx]) * frac
            }
            resampled = out
        }

        var outInts = [Int16](repeating: 0, count: resampled.count)
        for i in 0..<resampled.count {
            let clamped = max(-1.0, min(1.0, resampled[i]))
            let scaled = clamped < 0 ? (clamped * 32768.0) : (clamped * 32767.0)
            outInts[i] = Int16(max(-32768, min(32767, Int(scaled.rounded())))).littleEndian
        }
        return outInts.withUnsafeBytes { Data($0) }
    }

    /// Loads any `AVAudioFile`-readable recording into 16 kHz mono float32 PCM samples.
    public static func loadAudio16kMono(from url: URL) throws -> [Float] {
        if let fastSamples = loadPCM16WAV16kMonoFastPath(from: url) {
            return fastSamples
        }

        let file = try AVAudioFile(forReading: url)
        let totalSourceFrames = file.length
        guard totalSourceFrames > 0 else { return [] }

        let sourceFormat = file.processingFormat
        let inputChunkFrames: AVAudioFrameCount = 16_384
        if sourceFormat.sampleRate == sampleRate,
           sourceFormat.channelCount == 1,
           sourceFormat.commonFormat == .pcmFormatFloat32,
           !sourceFormat.isInterleaved {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputChunkFrames) else {
                throw CohereNanoRuntimeError.invalidAudio
            }
            var samples: [Float] = []
            if totalSourceFrames > 0, totalSourceFrames < 32_000_000 {
                samples.reserveCapacity(Int(totalSourceFrames))
            }
            while file.framePosition < totalSourceFrames {
                let remaining = totalSourceFrames - file.framePosition
                let toRead = AVAudioFrameCount(min(Int64(inputChunkFrames), remaining))
                guard toRead > 0 else { break }
                buffer.frameLength = 0
                try file.read(into: buffer, frameCount: toRead)
                let readCount = Int(buffer.frameLength)
                guard readCount > 0, let channel = buffer.floatChannelData?[0] else { break }
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: readCount))
                if readCount < Int(toRead) { break }
            }
            return samples
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw CohereNanoRuntimeError.invalidAudio
        }

        let ratio = sampleRate / max(sourceFormat.sampleRate, 1)
        let outputChunkFrames = max(AVAudioFrameCount(4096), AVAudioFrameCount(ceil(Double(inputChunkFrames) * ratio)) + 64)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputChunkFrames),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputChunkFrames) else {
            throw CohereNanoRuntimeError.invalidAudio
        }

        var samples: [Float] = []
        let estimated = Int(ceil(Double(totalSourceFrames) * ratio))
        if estimated > 0, estimated < 32_000_000 {
            samples.reserveCapacity(estimated)
        }

        var reachedEOF = false
        var readError: Error?
        while true {
            outputBuffer.frameLength = 0
            var convertError: NSError?
            let status = converter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = totalSourceFrames - file.framePosition
                if remaining <= 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let toRead = AVAudioFrameCount(min(Int64(inputChunkFrames), remaining))
                do {
                    inputBuffer.frameLength = 0
                    try file.read(into: inputBuffer, frameCount: toRead)
                    if inputBuffer.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inputBuffer
                } catch {
                    let nsError = error as NSError
                    // CoreAudio throws OSStatus -39 (kAudioFileEndOfFileError) if a codec hits EOF early.
                    if nsError.code == -39 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    readError = error
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if let convertError { throw convertError }

            let produced = Int(outputBuffer.frameLength)
            if produced > 0, let channel = outputBuffer.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: produced))
            }
            if status == .endOfStream || (status == .inputRanDry && reachedEOF) {
                break
            }
            if status == .error {
                throw CohereNanoRuntimeError.invalidAudio
            }
        }
        return samples
    }

    public static func isSilent(_ samples: ArraySlice<Float>, rmsThreshold: Float = silenceRMSThreshold) -> Bool {
        guard samples.count >= hopLength else { return true }
        var rms: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(buf.count))
        }
        return !rms.isFinite || rms < rmsThreshold
    }

    /// Splits recordings longer than 35 s at the lowest-RMS 100 ms window inside `[28 s, 34.5 s]`.
    public static func splitChunks(
        _ samples: [Float],
        maxSamples: Int = maxChunkSamples,
        searchStart: Int = splitSearchStart,
        searchEnd: Int = splitSearchEnd,
        windowSamples: Int = splitWindowSamples,
        strideSamples: Int = splitStrideSamples
    ) -> [ArraySlice<Float>] {
        guard !samples.isEmpty, maxSamples > 0 else { return [] }
        guard samples.count > maxSamples else { return [samples[...]] }
        var chunks: [ArraySlice<Float>] = []
        var start = 0
        let total = samples.count
        let clampedWindow = max(0, min(windowSamples, total))
        let halfWin = clampedWindow / 2
        let clampedSearchStart = max(0, searchStart)
        let clampedSearchEnd = max(clampedSearchStart, min(searchEnd, maxSamples))

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            while total - start > maxSamples {
                let maxPos = total - clampedWindow
                let lo = max(start, min(start + clampedSearchStart, maxPos))
                let hi = min(start + clampedSearchEnd, maxPos)
                var bestSplit = start + maxSamples
                if lo <= hi, clampedWindow > 0 {
                    var bestEnergy = Float.infinity
                    var pos = lo
                    while pos <= hi {
                        var sumSq: Float = 0
                        vDSP_svesq(base + pos, 1, &sumSq, vDSP_Length(clampedWindow))
                        if sumSq < bestEnergy {
                            bestEnergy = sumSq
                            bestSplit = pos + halfWin
                        }
                        pos += max(1, strideSamples)
                    }
                }
                if bestSplit <= start { bestSplit = min(start + maxSamples, total) }
                chunks.append(samples[start..<bestSplit])
                start = bestSplit
            }
            if start < total {
                chunks.append(samples[start..<total])
            }
        }
        return chunks
    }

    /// Transposes a row-major `(128, 257)` mel filterbank into `(257, 128)` for `vDSP_mmul`.
    public static func loadTransposedMelFilters(from url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        let expectedCount = nMels * nFreqs
        guard data.count == expectedCount * MemoryLayout<Float>.size else {
            throw CohereNanoRuntimeError.invalidResourceSize(url.lastPathComponent)
        }
        var raw = [Float](repeating: 0, count: expectedCount)
        _ = raw.withUnsafeMutableBytes { data.copyBytes(to: $0, count: data.count) }
        var transposed = [Float](repeating: 0, count: expectedCount)
        vDSP_mtrans(raw, 1, &transposed, 1, vDSP_Length(nFreqs), vDSP_Length(nMels))
        return transposed
    }

    /// Exact NeMo/HuggingFace Conv2D subsampling lengths across 3 stride-2 layers.
    public static func subsamplingStepLens(_ n: Int) -> (Int, Int, Int) {
        let l1 = (n + 2 - 3) / 2 + 1
        let l2 = (l1 + 2 - 3) / 2 + 1
        let l3 = (l2 + 2 - 3) / 2 + 1
        return (l1, l2, l3)
    }

    /// Pure-Swift Accelerate log-mel frontend matching `CohereAsrFeatureExtractor` (`dither = 0`).
    /// Returns row-major `(validFrames, 128)` normalized log-mel values.
    public static func extractMel(
        samples: ArraySlice<Float>,
        melFiltersTransposed: [Float]
    ) -> (mel: [Float], validFrames: Int) {
        let count = samples.count
        let validFrames = min(count / hopLength, maxMelFrames)
        guard validFrames > 0,
              melFiltersTransposed.count >= nFreqs * nMels,
              let fftSetup = sharedFFTSetup else {
            return ([], 0)
        }

        // Compute power spectrogram inside an inner scope so `padded` (up to 2.24 MB) is freed
        // before allocating `mel`, keeping peak keyboard RAM low.
        let totalMel = validFrames * nMels
        var mel = [Float](repeating: 0, count: totalMel)
        do {
            let pad = nFFT / 2 // 256 (center=True, constant=0)
            var powerSpec = [Float](repeating: 0, count: validFrames * nFreqs)
            do {
                var padded = [Float](repeating: 0, count: count + 2 * pad)
                samples.withUnsafeBufferPointer { src in
                    guard let sb = src.baseAddress, count > 0 else { return }
                    padded.withUnsafeMutableBufferPointer { dst in
                        guard let db = dst.baseAddress else { return }
                        db[pad] = sb[0]
                        if count > 1 {
                            var negPreEmphasis = -preEmphasis
                            // db[pad + 1 + k] = sb[k] * (-preEmphasis) + sb[k + 1]
                            vDSP_vsma(
                                sb, 1,
                                &negPreEmphasis,
                                sb + 1, 1,
                                db + pad + 1, 1,
                                vDSP_Length(count - 1)
                            )
                        }
                    }
                }

                var frame = [Float](repeating: 0, count: nFFT)
                var realBuf = [Float](repeating: 0, count: nFFT / 2)
                var imagBuf = [Float](repeating: 0, count: nFFT / 2)
                var magBuf = [Float](repeating: 0, count: nFFT / 2)
                var quarter: Float = 0.25
                let win = hannWindow
                let halfFFT = vDSP_Length(nFFT / 2)

                padded.withUnsafeBufferPointer { pb in
                    guard let pBase = pb.baseAddress else { return }
                    realBuf.withUnsafeMutableBufferPointer { rb in
                        imagBuf.withUnsafeMutableBufferPointer { ib in
                            frame.withUnsafeMutableBufferPointer { fb in
                                magBuf.withUnsafeMutableBufferPointer { mb in
                                    powerSpec.withUnsafeMutableBufferPointer { psb in
                                        var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                                        for f in 0..<validFrames {
                                            let start = f * hopLength
                                            vDSP_vmul(pBase + start, 1, win, 1, fb.baseAddress!, 1, vDSP_Length(nFFT))
                                            fb.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: nFFT / 2) { cp in
                                                vDSP_ctoz(cp, 2, &split, 1, halfFFT)
                                            }
                                            vDSP_fft_zrip(fftSetup, &split, 1, fftLog2N, FFTDirection(kFFTDirection_Forward))
                                            // vDSP_fft_zrip scales by 2x -> multiply squared magnitudes by 0.25.
                                            vDSP_zvmags(&split, 1, mb.baseAddress!, 1, halfFFT)
                                            vDSP_vsmul(mb.baseAddress!, 1, &quarter, mb.baseAddress!, 1, halfFFT)

                                            let base = f * nFreqs
                                            let dc = rb[0] * 0.5
                                            let nyq = ib[0] * 0.5
                                            psb[base] = dc * dc
                                            psb[base + nFreqs - 1] = nyq * nyq
                                            if nFreqs > 2 {
                                                memcpy(
                                                    psb.baseAddress! + base + 1,
                                                    mb.baseAddress! + 1,
                                                    (nFreqs - 2) * MemoryLayout<Float>.size
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // (validFrames, 257) x (257, 128) -> (validFrames, 128)
            vDSP_mmul(
                powerSpec, 1,
                melFiltersTransposed, 1,
                &mel, 1,
                vDSP_Length(validFrames),
                vDSP_Length(nMels),
                vDSP_Length(nFreqs)
            )
        }

        // Add log guard and take natural log in-place to avoid allocating two extra 1.8 MB arrays.
        var guardVal = logGuard
        var count32 = Int32(totalMel)
        mel.withUnsafeMutableBufferPointer { mb in
            guard let ptr = mb.baseAddress else { return }
            vDSP_vsadd(ptr, 1, &guardVal, ptr, 1, vDSP_Length(totalMel))
            vvlogf(ptr, ptr, &count32)
        }

        // Per-mel-bin normalization with Bessel variance (validFrames - 1), vectorized row-major via vDSP.
        if validFrames == 1 {
            for i in 0..<totalMel { mel[i] = 0 }
        } else {
            var invN = 1.0 / Float(validFrames)
            var invNm1 = 1.0 / Float(validFrames - 1)
            var means = [Float](repeating: 0, count: nMels)
            var negMeans = [Float](repeating: 0, count: nMels)
            var varSums = [Float](repeating: 0, count: nMels)
            var invStds = [Float](repeating: 0, count: nMels)
            var diffRow = [Float](repeating: 0, count: nMels)
            let mLen = vDSP_Length(nMels)

            mel.withUnsafeMutableBufferPointer { mb in
                guard let mBase = mb.baseAddress else { return }
                means.withUnsafeMutableBufferPointer { meansBuf in
                    negMeans.withUnsafeMutableBufferPointer { negMeansBuf in
                        varSums.withUnsafeMutableBufferPointer { varBuf in
                            invStds.withUnsafeMutableBufferPointer { invStdBuf in
                                diffRow.withUnsafeMutableBufferPointer { diffBuf in
                                    guard let meansPtr = meansBuf.baseAddress,
                                          let negMeansPtr = negMeansBuf.baseAddress,
                                          let varPtr = varBuf.baseAddress,
                                          let invStdPtr = invStdBuf.baseAddress,
                                          let diffPtr = diffBuf.baseAddress else { return }

                                    for f in 0..<validFrames {
                                        vDSP_vadd(meansPtr, 1, mBase + f * nMels, 1, meansPtr, 1, mLen)
                                    }
                                    vDSP_vsmul(meansPtr, 1, &invN, meansPtr, 1, mLen)
                                    vDSP_vneg(meansPtr, 1, negMeansPtr, 1, mLen)

                                    for f in 0..<validFrames {
                                        vDSP_vadd(mBase + f * nMels, 1, negMeansPtr, 1, diffPtr, 1, mLen)
                                        vDSP_vma(diffPtr, 1, diffPtr, 1, varPtr, 1, varPtr, 1, mLen)
                                    }
                                    vDSP_vsmul(varPtr, 1, &invNm1, varPtr, 1, mLen)
                                    var countMels32 = Int32(nMels)
                                    vvsqrtf(invStdPtr, varPtr, &countMels32)
                                    var eps = normEps
                                    vDSP_vsadd(invStdPtr, 1, &eps, invStdPtr, 1, mLen)
                                    var one: Float = 1.0
                                    vDSP_svdiv(&one, invStdPtr, 1, invStdPtr, 1, mLen)

                                    for f in 0..<validFrames {
                                        let rowPtr = mBase + f * nMels
                                        vDSP_vadd(rowPtr, 1, negMeansPtr, 1, rowPtr, 1, mLen)
                                        vDSP_vmul(rowPtr, 1, invStdPtr, 1, rowPtr, 1, mLen)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return (mel, validFrames)
    }

    /// Joins non-empty chunk transcripts with a space, omitting spaces between CJK characters
    /// and cleaning up accidental single-word or suffix duplicates across chunk boundaries
    /// (e.g. `"multilaterales."` + `"Laterales."`).
    public static func joinTranscripts(_ parts: [String]) -> String {
        let nonEmpty = parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var joined = nonEmpty.first else { return "" }
        for rawPart in nonEmpty.dropFirst() {
            let part = deduplicateBoundary(previous: joined, next: rawPart)
            guard !part.isEmpty else { continue }
            if let last = joined.unicodeScalars.last,
               let first = part.unicodeScalars.first,
               isCJKNoSpace(last) && isCJKNoSpace(first) {
                joined.append(part)
            } else {
                joined.append(" ")
                joined.append(part)
            }
        }
        return joined
    }

    private static func deduplicateBoundary(previous: String, next: String) -> String {
        let prevTokens = previous.split(whereSeparator: \.isWhitespace)
        let nextTokens = next.split(whereSeparator: \.isWhitespace)
        guard let lastPrevRaw = prevTokens.last, let firstNextRaw = nextTokens.first else {
            return next
        }
        let stripPunct: (Substring) -> String = { token in
            token.trimmingCharacters(in: .punctuationCharacters)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        let prevWord = stripPunct(lastPrevRaw)
        let nextWord = stripPunct(firstNextRaw)
        guard !prevWord.isEmpty, !nextWord.isEmpty else { return next }

        // Drop a single-word tail that is an exact suffix (>= 4 chars) of the previous chunk's
        // final word (classic split across a long word like "multilaterales." + "Laterales.").
        if nextTokens.count == 1,
           nextWord.count >= 4,
           prevWord.count > nextWord.count,
           prevWord.hasSuffix(nextWord) {
            return ""
        }
        // Drop a single-word tail that duplicates the exact previous word (>= 3 chars) at the cut.
        if nextTokens.count == 1, prevWord.count >= 3, prevWord == nextWord {
            return ""
        }
        return next
    }

    private static func isCJKNoSpace(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, // CJK symbols & punctuation
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF01...0xFF60, // Fullwidth forms
             0xFF65...0xFF9F, // Halfwidth Katakana
             0x20000...0x2FA1F: // CJK Extensions B–F
            true
        default:
            false
        }
    }
}

/// Minimal decoder for HuggingFace SentencePiece-BPE `tokenizer.json`:
/// `Replace("▁" -> " ") -> ByteFallback (<0xXX>) -> Fuse -> Strip`, skipping special tokens.
public struct CohereNanoTokenizer: Sendable {
    private let pieces: [String]
    private let byteFallback: [UInt8?]
    private let specialIDs: Set<Int>
    private let specialTokenIDsByName: [String: Int32]

    init(contentsOf url: URL, expectedVocabSize: Int = 16_384) throws {
        let parsed: ([String], [UInt8?], Set<Int>, [String: Int32]) = try autoreleasepool {
            let data = try Data(contentsOf: url)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let model = root["model"] as? [String: Any],
                  let vocab = model["vocab"] as? [String: Int] else {
                throw CohereNanoRuntimeError.invalidTokenizer
            }

            var maxID = expectedVocabSize - 1
            for id in vocab.values where id > maxID { maxID = id }
            let added = root["added_tokens"] as? [[String: Any]] ?? []
            for entry in added {
                if let id = entry["id"] as? Int, id > maxID { maxID = id }
            }

            let size = maxID + 1
            var pieces = [String](repeating: "", count: size)
            var byteFallback = [UInt8?](repeating: nil, count: size)
            var specialIDs = Set<Int>()
            var specialTokenIDsByName: [String: Int32] = [:]

            for (token, id) in vocab where id >= 0 && id < size {
                if let byte = Self.parseByteToken(token) {
                    byteFallback[id] = byte
                } else {
                    pieces[id] = token.replacingOccurrences(of: "\u{2581}", with: " ")
                }
                if Self.isControlToken(token) {
                    specialIDs.insert(id)
                    specialTokenIDsByName[token] = Int32(id)
                }
            }

            for entry in added {
                guard let id = entry["id"] as? Int, id >= 0 && id < size else { continue }
                if let content = entry["content"] as? String {
                    if let byte = Self.parseByteToken(content) {
                        byteFallback[id] = byte
                    } else {
                        byteFallback[id] = nil
                        pieces[id] = content.replacingOccurrences(of: "\u{2581}", with: " ")
                    }
                    if (entry["special"] as? Bool) == true || Self.isControlToken(content) {
                        specialIDs.insert(id)
                        specialTokenIDsByName[content] = Int32(id)
                    }
                } else if (entry["special"] as? Bool) == true {
                    specialIDs.insert(id)
                }
            }
            return (pieces, byteFallback, specialIDs, specialTokenIDsByName)
        }

        self.pieces = parsed.0
        self.byteFallback = parsed.1
        self.specialIDs = parsed.2
        self.specialTokenIDsByName = parsed.3
    }

    public func specialTokenID(for token: String) -> Int32? {
        specialTokenIDsByName[token]
    }

    public func decode(_ tokenIDs: [Int]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(tokenIDs.count * 4)
        for id in tokenIDs {
            guard id >= 0 && id < pieces.count, !specialIDs.contains(id) else { continue }
            if let rawByte = byteFallback[id] {
                bytes.append(rawByte)
            } else {
                bytes.append(contentsOf: pieces[id].utf8)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isControlToken(_ token: String) -> Bool {
        token.hasPrefix("<|") && token.hasSuffix("|>")
    }

    private static func parseByteToken(_ token: String) -> UInt8? {
        guard token.count == 6, token.hasPrefix("<0x"), token.hasSuffix(">") else { return nil }
        let start = token.index(token.startIndex, offsetBy: 3)
        let end = token.index(start, offsetBy: 2)
        return UInt8(token[start..<end], radix: 16)
    }
}
