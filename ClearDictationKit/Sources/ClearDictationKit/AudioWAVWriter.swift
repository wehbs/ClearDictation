import Accelerate
import Foundation

public enum AudioWAVWriterError: LocalizedError, Equatable, Sendable {
    case invalidSampleRate(Double)
    case couldNotCreateFile(URL)

    public var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let rate):
            "Invalid audio sample rate: \(rate)."
        case .couldNotCreateFile(let url):
            "Could not create WAV file at \(url.path)."
        }
    }
}

public struct AudioEnergyMetrics: Equatable, Sendable {
    public let peak: Float
    public let maxWindowRMS: Float
    public let sampleCount: Int

    public var hasAudibleAudio: Bool {
        // Pure digital silence or noise-suppressed room floor sits well below these thresholds,
        // while even quiet whispered speech on an iPhone mic exceeds them comfortably.
        sampleCount > 0 && (peak >= 0.012 || maxWindowRMS >= 0.003)
    }
}

public final class AudioWAVWriter: @unchecked Sendable {
    public let url: URL
    public let sampleRate: Double

    private static let channels: UInt16 = 1
    private static let bitsPerSample: UInt16 = 16
    private static let bytesPerFrame: Int64 = 2
    private static let headerSize: Int = 44

    private let queue = DispatchQueue(label: "wehbellc.ClearDictation.AudioWAVWriter")
    private var fileHandle: FileHandle?
    private var dataBytesWritten: Int64 = 0
    private var isClosed = false
    private var finalStats: (frames: Int64, durationSeconds: Double) = (0, 0)

    public init(url: URL, sampleRate: Double) throws {
        let maxSampleRate = Double(UInt32.max / UInt32(Self.bytesPerFrame))
        guard sampleRate.isFinite, sampleRate >= 1, sampleRate <= maxSampleRate else {
            throw AudioWAVWriterError.invalidSampleRate(sampleRate)
        }

        self.url = url
        self.sampleRate = sampleRate

        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }

        guard fileManager.createFile(atPath: url.path, contents: nil) else {
            throw AudioWAVWriterError.couldNotCreateFile(url)
        }

        let handle = try FileHandle(forWritingTo: url)
        let placeholderHeader = Self.makeWAVHeader(sampleRate: sampleRate, dataByteCount: 0)
        try handle.write(contentsOf: placeholderHeader)
        self.fileHandle = handle
    }

    deinit {
        if let handle = fileHandle {
            try? handle.close()
        }
    }

    public func append(pcm16Data: Data) {
        guard !pcm16Data.isEmpty else { return }
        queue.async { [self] in
            guard !isClosed, let handle = fileHandle else { return }
            do {
                try handle.write(contentsOf: pcm16Data)
                dataBytesWritten += Int64(pcm16Data.count)
            } catch {
                // Keep writer resilient on transient I/O errors during live capture.
            }
        }
    }

    public func finish() -> (frames: Int64, durationSeconds: Double) {
        queue.sync {
            if isClosed {
                return finalStats
            }
            isClosed = true

            if let handle = fileHandle {
                if dataBytesWritten % Self.bytesPerFrame != 0 {
                    // Pad trailing odd byte so 16-bit PCM frames stay aligned.
                    do {
                        try handle.write(contentsOf: Data([0]))
                        dataBytesWritten += 1
                    } catch {
                        dataBytesWritten -= 1
                    }
                }

                // Keep Subchunk2Size even so 16-bit PCM frame alignment is preserved when clamping.
                let maxEvenByteCount = Int64(UInt32.max - 37)
                let clampedByteCount = UInt32(min(max(dataBytesWritten, 0), maxEvenByteCount))
                let header = Self.makeWAVHeader(sampleRate: sampleRate, dataByteCount: clampedByteCount)
                do {
                    try handle.seek(toOffset: 0)
                    try handle.write(contentsOf: header)
                } catch {
                    // Best-effort header rewrite before closing temporary scratch WAV.
                }
                try? handle.close()
                fileHandle = nil
            }

            let frames = dataBytesWritten / Self.bytesPerFrame
            let duration = Double(frames) / sampleRate
            finalStats = (frames: frames, durationSeconds: duration)
            return finalStats
        }
    }

    public func discard() {
        queue.sync {
            isClosed = true
            if let handle = fileHandle {
                try? handle.close()
                fileHandle = nil
            }
            dataBytesWritten = 0
            finalStats = (0, 0)
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Audio Energy Analysis

    /// Analyzes 16-bit mono PCM WAV file on disk using memory mapping to avoid heap spikes.
    public static func analyzeEnergy(at url: URL) throws -> AudioEnergyMetrics {
        let mapped = try Data(contentsOf: url, options: .mappedIfSafe)
        return analyzeEnergy(wavData: mapped)
    }

    /// Analyzes 16-bit mono PCM WAV bytes (after the 44-byte RIFF/WAVE header) to detect pure silence.
    public static func analyzeEnergy(wavData: Data) -> AudioEnergyMetrics {
        guard wavData.count > headerSize else {
            return AudioEnergyMetrics(peak: 0, maxWindowRMS: 0, sampleCount: 0)
        }

        let pcmByteCount = wavData.count - headerSize
        let sampleCount = pcmByteCount / 2
        guard sampleCount > 0 else {
            return AudioEnergyMetrics(peak: 0, maxWindowRMS: 0, sampleCount: 0)
        }

        // Read SampleRate from standard WAV header (bytes 24..<28) when plausible, else assume 16 kHz.
        let headerRate: Int = wavData.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let rate = UInt32(bytes[24])
                | (UInt32(bytes[25]) << 8)
                | (UInt32(bytes[26]) << 16)
                | (UInt32(bytes[27]) << 24)
            return (1_000...192_000).contains(rate) ? Int(rate) : 16_000
        }
        let targetWindow = max(1, headerRate / 10) // 100ms window
        let windowSize = min(sampleCount, targetWindow)
        var peak: Float = 0
        var maxWindowRMS: Float = 0

        let usedVectorized: Bool = wavData.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            let pcmAddress = base.advanced(by: headerSize)
            guard Int(bitPattern: pcmAddress) % MemoryLayout<Int16>.alignment == 0 else {
                return false
            }
            let int16Ptr = pcmAddress.assumingMemoryBound(to: Int16.self)
            var scratch = [Float](repeating: 0, count: windowSize)
            var invScale: Float = 1.0 / 32768.0
            var offset = 0

            scratch.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                while offset < sampleCount {
                    let count = min(windowSize, sampleCount - offset)
                    vDSP_vflt16(int16Ptr + offset, 1, dstBase, 1, vDSP_Length(count))
                    vDSP_vsmul(dstBase, 1, &invScale, dstBase, 1, vDSP_Length(count))

                    var windowPeak: Float = 0
                    vDSP_maxmgv(dstBase, 1, &windowPeak, vDSP_Length(count))
                    if windowPeak > peak {
                        peak = windowPeak
                    }

                    var sumSq: Float = 0
                    vDSP_svesq(dstBase, 1, &sumSq, vDSP_Length(count))
                    // Divide partial tail by the full window size when >= 1 full window existed so a tiny
                    // boundary click in a 1-sample tail cannot artificially inflate RMS above the gate.
                    let denominator = (count < windowSize && sampleCount >= targetWindow)
                        ? Float(windowSize)
                        : Float(count)
                    let rms = sqrt(sumSq / denominator)
                    if rms > maxWindowRMS {
                        maxWindowRMS = rms
                    }
                    offset += count
                }
            }
            return true
        }

        if !usedVectorized {
            var windowSumSquares: Double = 0
            var windowFrames = 0
            wavData.withUnsafeBytes { rawBuffer in
                let bytes = rawBuffer.bindMemory(to: UInt8.self)
                var offset = headerSize
                for _ in 0..<sampleCount {
                    let lo = UInt16(bytes[offset])
                    let hi = UInt16(bytes[offset + 1])
                    let sampleInt = Int16(bitPattern: lo | (hi << 8))
                    let normalized = abs(Float(sampleInt)) / 32768.0
                    if normalized > peak {
                        peak = normalized
                    }
                    windowSumSquares += Double(normalized * normalized)
                    windowFrames += 1
                    if windowFrames >= windowSize {
                        let rms = Float(sqrt(windowSumSquares / Double(windowFrames)))
                        if rms > maxWindowRMS {
                            maxWindowRMS = rms
                        }
                        windowSumSquares = 0
                        windowFrames = 0
                    }
                    offset += 2
                }
            }
            if windowFrames > 0 {
                let denominator = sampleCount >= targetWindow ? Double(windowSize) : Double(windowFrames)
                let rms = Float(sqrt(windowSumSquares / denominator))
                if rms > maxWindowRMS {
                    maxWindowRMS = rms
                }
            }
        }

        return AudioEnergyMetrics(peak: peak, maxWindowRMS: maxWindowRMS, sampleCount: sampleCount)
    }

    // MARK: - RIFF/WAVE Header

    private static func makeWAVHeader(sampleRate: Double, dataByteCount: UInt32) -> Data {
        let rate = UInt32(sampleRate.rounded())
        let byteRate = rate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let riffChunkSize = UInt32(36) &+ dataByteCount

        var header = Data(capacity: headerSize)
        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        header.appendLittleEndian(riffChunkSize)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        header.appendLittleEndian(UInt32(16))               // Subchunk1Size (PCM)
        header.appendLittleEndian(UInt16(1))                // AudioFormat (1 = PCM)
        header.appendLittleEndian(channels)                 // NumChannels (1 = mono)
        header.appendLittleEndian(rate)                     // SampleRate
        header.appendLittleEndian(byteRate)                 // ByteRate
        header.appendLittleEndian(blockAlign)               // BlockAlign
        header.appendLittleEndian(bitsPerSample)            // BitsPerSample (16)
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        header.appendLittleEndian(dataByteCount)            // Subchunk2Size
        return header
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { buffer in
            append(contentsOf: buffer)
        }
    }
}
