import AVFoundation
import CoreML
import Foundation
import Testing
@testable import ClearDictationKit

@Suite("AudioWAVWriter")
struct AudioWAVWriterTests {
    private func temporaryWAVURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ClearDictationKitTests-\(UUID().uuidString)")
            .appendingPathComponent("recording.wav")
    }

    private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    @Test("Writes valid RIFF/WAVE 16-bit mono PCM header, payload, and accurate duration")
    func writesValidWAVHeaderAndPayload() throws {
        let url = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let sampleRate = 16_000.0
        let writer = try AudioWAVWriter(url: url, sampleRate: sampleRate)

        // Write 0.5 seconds of 440Hz sine wave across 4 incremental chunks (8000 frames = 16000 bytes).
        let totalFrames = 8_000
        let chunkFrames = 2_000
        var expectedPCM = Data(capacity: totalFrames * 2)

        for chunkIndex in 0..<4 {
            var chunkData = Data(capacity: chunkFrames * 2)
            for i in 0..<chunkFrames {
                let frame = chunkIndex * chunkFrames + i
                let sample = Int16((sin(2.0 * .pi * 440.0 * Double(frame) / sampleRate) * 16_000.0).rounded())
                var le = sample.littleEndian
                withUnsafeBytes(of: &le) { chunkData.append(contentsOf: $0) }
            }
            expectedPCM.append(chunkData)
            writer.append(pcm16Data: chunkData)
        }

        let stats = writer.finish()
        #expect(stats.frames == Int64(totalFrames))
        #expect(abs(stats.durationSeconds - 0.5) < 0.0001)

        // Calling finish() a second time is idempotent.
        let secondStats = writer.finish()
        #expect(secondStats.frames == stats.frames)
        #expect(secondStats.durationSeconds == stats.durationSeconds)

        let fileData = try Data(contentsOf: url)
        #expect(fileData.count == 44 + expectedPCM.count)

        // Validate RIFF/WAVE header bytes.
        #expect(String(data: fileData[0..<4], encoding: .ascii) == "RIFF")
        #expect(readUInt32LE(fileData, at: 4) == UInt32(36 + expectedPCM.count))
        #expect(String(data: fileData[8..<12], encoding: .ascii) == "WAVE")
        #expect(String(data: fileData[12..<16], encoding: .ascii) == "fmt ")
        #expect(readUInt32LE(fileData, at: 16) == 16)          // PCM subchunk size
        #expect(readUInt16LE(fileData, at: 20) == 1)           // Linear PCM
        #expect(readUInt16LE(fileData, at: 22) == 1)           // Mono
        #expect(readUInt32LE(fileData, at: 24) == 16_000)      // Sample rate
        #expect(readUInt32LE(fileData, at: 28) == 32_000)      // Byte rate (16000 * 1 * 2)
        #expect(readUInt16LE(fileData, at: 32) == 2)           // Block align
        #expect(readUInt16LE(fileData, at: 34) == 16)          // Bits per sample
        #expect(String(data: fileData[36..<40], encoding: .ascii) == "data")
        #expect(readUInt32LE(fileData, at: 40) == UInt32(expectedPCM.count))

        // Validate PCM payload bytes match verbatim.
        #expect(fileData[44...] == expectedPCM)

        // Confirm AVFoundation accepts the file cleanly.
        let audioFile = try AVAudioFile(forReading: url)
        #expect(audioFile.fileFormat.channelCount == 1)
        #expect(audioFile.fileFormat.sampleRate == sampleRate)
        #expect(audioFile.length == AVAudioFramePosition(totalFrames))
    }

    @Test("Discard removes file and resets stats")
    func discardRemovesFile() throws {
        let url = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let writer = try AudioWAVWriter(url: url, sampleRate: 48_000)
        writer.append(pcm16Data: Data(repeating: 0x11, count: 400))
        writer.discard()

        #expect(!FileManager.default.fileExists(atPath: url.path))
        let stats = writer.finish()
        #expect(stats.frames == 0)
        #expect(stats.durationSeconds == 0)
    }

    @Test("Rejects non-positive, non-finite, and overflowing sample rates")
    func rejectsInvalidSampleRate() {
        let url = temporaryWAVURL()
        #expect(throws: AudioWAVWriterError.invalidSampleRate(0)) {
            _ = try AudioWAVWriter(url: url, sampleRate: 0)
        }
        #expect(throws: AudioWAVWriterError.invalidSampleRate(-16_000)) {
            _ = try AudioWAVWriter(url: url, sampleRate: -16_000)
        }
        #expect(throws: AudioWAVWriterError.self) {
            _ = try AudioWAVWriter(url: url, sampleRate: .nan)
        }
        #expect(throws: AudioWAVWriterError.self) {
            _ = try AudioWAVWriter(url: url, sampleRate: .infinity)
        }
        #expect(throws: AudioWAVWriterError.self) {
            _ = try AudioWAVWriter(url: url, sampleRate: Double(UInt32.max))
        }
    }

    @Test("Pads trailing odd byte to maintain 16-bit frame alignment")
    func padsOddByteCount() throws {
        let url = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let writer = try AudioWAVWriter(url: url, sampleRate: 16_000)
        writer.append(pcm16Data: Data([0x01, 0x02, 0x03]))
        let stats = writer.finish()

        #expect(stats.frames == 2)
        let fileData = try Data(contentsOf: url)
        #expect(fileData.count == 48)
        #expect(readUInt32LE(fileData, at: 40) == 4)
    }

    @Test("Analyzes WAV energy from memory-mapped file without over-weighting tiny tail windows")
    func analyzesEnergyAccurately() throws {
        let url = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // 48 kHz header: 48,000 silent frames (10 full 4800-sample windows) plus a 4-sample
        // sub-peak tail (Int16(300) -> 0.00915 < peak threshold 0.012). Without dividing the
        // partial tail by the full 4800-sample window size, its RMS would be 0.00915 >= 0.003.
        let writer = try AudioWAVWriter(url: url, sampleRate: 48_000)
        writer.append(pcm16Data: Data(repeating: 0, count: 48_000 * 2))
        var tail = Data()
        for _ in 0..<4 {
            var sample = Int16(300).littleEndian
            withUnsafeBytes(of: &sample) { tail.append(contentsOf: $0) }
        }
        writer.append(pcm16Data: tail)
        _ = writer.finish()

        let metrics = try AudioWAVWriter.analyzeEnergy(at: url)
        #expect(metrics.sampleCount == 48_004)
        #expect(metrics.maxWindowRMS < 0.001)
        #expect(metrics.hasAudibleAudio == false)

        // Sustained audible tone exceeds energy gate cleanly.
        let audibleURL = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: audibleURL.deletingLastPathComponent()) }
        let audibleWriter = try AudioWAVWriter(url: audibleURL, sampleRate: 16_000)
        var tone = Data(capacity: 8_000 * 2)
        for frame in 0..<8_000 {
            var sample = Int16((sin(2.0 * .pi * 440.0 * Double(frame) / 16_000.0) * 8_000.0).rounded()).littleEndian
            withUnsafeBytes(of: &sample) { tone.append(contentsOf: $0) }
        }
        audibleWriter.append(pcm16Data: tone)
        _ = audibleWriter.finish()

        let audibleMetrics = try AudioWAVWriter.analyzeEnergy(at: audibleURL)
        #expect(audibleMetrics.sampleCount == 8_000)
        #expect(audibleMetrics.hasAudibleAudio == true)

        // Verify vectorized aligned path and unaligned scalar fallback produce identical metrics.
        let alignedData = try Data(contentsOf: audibleURL)
        var prefixed = Data([0xFF])
        prefixed.append(alignedData)
        let unalignedSlice = prefixed.dropFirst()
        let unalignedMetrics = AudioWAVWriter.analyzeEnergy(wavData: unalignedSlice)
        #expect(unalignedMetrics.sampleCount == audibleMetrics.sampleCount)
        #expect(abs(unalignedMetrics.peak - audibleMetrics.peak) < 1e-6)
        #expect(abs(unalignedMetrics.maxWindowRMS - audibleMetrics.maxWindowRMS) < 1e-5)
    }

    @Test("CohereNanoFrontend fast-path loads 16 kHz mono Int16 WAV with exact Float32 values")
    func cohereFastPathWAVLoaderAccuracy() throws {
        let url = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let writer = try AudioWAVWriter(url: url, sampleRate: 16_000)
        let rawInt16: [Int16] = [0, 16_384, -16_384, 32_767, -32_768, 4_096, -8_192, 1_024]
        var pcm = Data(capacity: rawInt16.count * 2)
        for sample in rawInt16 {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        writer.append(pcm16Data: pcm)
        _ = writer.finish()

        let loaded = try CohereNanoFrontend.loadAudio16kMono(from: url)
        #expect(loaded.count == rawInt16.count)
        for (idx, expectedInt) in rawInt16.enumerated() {
            let expected = Float(expectedInt) / 32_768.0
            #expect(abs(loaded[idx] - expected) < 1e-6)
        }
    }

    @Test("CohereNanoRuntime vectorized argmaxFinite matches exact max, breaks ties on first index, and rejects NaN/Inf")
    func cohereArgmaxFiniteVectorized() throws {
        let vocab = 16_384
        let arr = try MLMultiArray(shape: [1, 1, NSNumber(value: vocab)], dataType: .float16)
        let ptr = arr.dataPointer.bindMemory(to: Float16.self, capacity: vocab)
        for i in 0..<vocab {
            ptr[i] = Float16(-2.5)
        }
        ptr[9_123] = Float16(12.25)
        ptr[14_000] = Float16(12.25) // Tie: must return first max index (9,123).

        var scratch = [Float](repeating: 0, count: vocab)
        let idx = try CohereNanoRuntime.argmaxFinite(arr, scratch: &scratch)
        #expect(idx == 9_123)

        // NaN must throw nonFiniteLogits.
        ptr[42] = Float16.nan
        #expect(throws: CohereNanoRuntimeError.nonFiniteLogits) {
            _ = try CohereNanoRuntime.argmaxFinite(arr, scratch: &scratch)
        }

        // +Inf must throw nonFiniteLogits.
        ptr[42] = Float16.infinity
        #expect(throws: CohereNanoRuntimeError.nonFiniteLogits) {
            _ = try CohereNanoRuntime.argmaxFinite(arr, scratch: &scratch)
        }

        // -Inf must throw nonFiniteLogits.
        ptr[42] = -Float16.infinity
        #expect(throws: CohereNanoRuntimeError.nonFiniteLogits) {
            _ = try CohereNanoRuntime.argmaxFinite(arr, scratch: &scratch)
        }
    }
}
