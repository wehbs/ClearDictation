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

    @Test("RIFF chunk parser ignores LIST/INFO metadata before data and admits quiet speech with clear crest factor")
    func riffMetadataAndQuietSpeechGate() throws {
        // 1. WAV with a LIST/INFO chunk ("Lavf61.7.100") before silent PCM data must NOT spoof audible peak.
        var wavWithList = Data()
        let infoPayload = Data("INFOISFT\u{000C}\u{0000}\u{0000}\u{0000}Lavf61.7.100".utf8)
        let silentPCM = Data(repeating: 0, count: 3_200 * 2) // 200 ms of zeros at 16 kHz
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { wavWithList.append(contentsOf: $0) }
        }
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { wavWithList.append(contentsOf: $0) }
        }
        let bodySize = 4 + (8 + 16) + (8 + infoPayload.count) + (8 + silentPCM.count)
        wavWithList.append(contentsOf: "RIFF".utf8)
        appendU32(UInt32(bodySize))
        wavWithList.append(contentsOf: "WAVE".utf8)
        wavWithList.append(contentsOf: "fmt ".utf8)
        appendU32(16)
        appendU16(1)      // PCM
        appendU16(1)      // mono
        appendU32(16_000) // sample rate
        appendU32(32_000) // byte rate
        appendU16(2)      // block align
        appendU16(16)     // bits per sample
        wavWithList.append(contentsOf: "LIST".utf8)
        appendU32(UInt32(infoPayload.count))
        wavWithList.append(infoPayload)
        wavWithList.append(contentsOf: "data".utf8)
        appendU32(UInt32(silentPCM.count))
        wavWithList.append(silentPCM)

        let listMetrics = AudioWAVWriter.analyzeEnergy(wavData: wavWithList)
        #expect(listMetrics.sampleCount == 3_200)
        #expect(listMetrics.peak == 0)
        #expect(listMetrics.hasAudibleAudio == false)

        // 2. Quiet speech-like pulses (peak ~0.006, window RMS ~0.0018 across >=2 windows, crest >= 2)
        //    must pass the quiet speech gate, while constant low-level DC/floor (crest == 1) must fail.
        let quietURL = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: quietURL.deletingLastPathComponent()) }
        let quietWriter = try AudioWAVWriter(url: quietURL, sampleRate: 16_000)
        var quietPCM = Data(capacity: 6_400 * 2) // 400 ms = 4 windows
        for frame in 0..<6_400 {
            // Short vocal bursts with ~3.3x crest factor: peak 200 (~0.0061), RMS ~0.0018
            let inBurst = (frame % 160) < 28
            let value: Int16 = inBurst ? ((frame % 2 == 0) ? 200 : -200) : 0
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { quietPCM.append(contentsOf: $0) }
        }
        quietWriter.append(pcm16Data: quietPCM)
        _ = quietWriter.finish()

        let quietMetrics = try AudioWAVWriter.analyzeEnergy(at: quietURL)
        #expect(quietMetrics.peak < 0.012)
        #expect(quietMetrics.maxWindowRMS < 0.003)
        #expect(quietMetrics.maxWindowRMS >= 0.0015)
        #expect(quietMetrics.hasAudibleAudio == true)

        // Constant low floor (RMS == peak == 0.0018, crest == 1.0) must be rejected.
        let floorURL = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: floorURL.deletingLastPathComponent()) }
        let floorWriter = try AudioWAVWriter(url: floorURL, sampleRate: 16_000)
        var floorPCM = Data(capacity: 6_400 * 2)
        for frame in 0..<6_400 {
            let value: Int16 = (frame % 2 == 0) ? 60 : -60 // ~0.00183 constant amplitude
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { floorPCM.append(contentsOf: $0) }
        }
        floorWriter.append(pcm16Data: floorPCM)
        _ = floorWriter.finish()

        let floorMetrics = try AudioWAVWriter.analyzeEnergy(at: floorURL)
        #expect(floorMetrics.hasAudibleAudio == false)
    }

    @Test("8 kHz Bluetooth HFP WAV loads and resamples smoothly to 16 kHz without EOF errors")
    func bluetooth8kHFPLoadsAndResamples() throws {
        let url = temporaryWAVURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let writer = try AudioWAVWriter(url: url, sampleRate: 8_000)
        let frames8k = 8_000 // 1.0 s at 8 kHz
        var pcm8k = Data(capacity: frames8k * 2)
        for i in 0..<frames8k {
            let sample = Int16((sin(2.0 * .pi * 440.0 * Double(i) / 8_000.0) * 12_000.0).rounded())
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm8k.append(contentsOf: $0) }
        }
        writer.append(pcm16Data: pcm8k)
        _ = writer.finish()

        let loaded = try CohereNanoFrontend.loadAudio16kMono(from: url)
        #expect(loaded.count == frames8k * 2)
        #expect(!CohereNanoFrontend.isSilent(loaded[...]))

        // Live PCM16 resampler must also upsample 8 kHz -> 16 kHz cleanly.
        let resampled = CohereNanoFrontend.resamplePCM16To16k(pcm8k, fromSampleRate: 8_000)
        #expect(resampled?.count == pcm8k.count * 2)
    }

    @Test("joinTranscripts deduplicates boundary suffix echoes and runtime detects 2-4 token n-gram loops")
    func boundaryDedupAndNGramLoopDetection() {
        #expect(
            CohereNanoFrontend.joinTranscripts([
                "acuerdos internacionales bilaterales y multilaterales.",
                "Laterales.",
            ]) == "acuerdos internacionales bilaterales y multilaterales."
        )
        #expect(
            CohereNanoFrontend.joinTranscripts(["check this", "this"]) == "check this"
        )
        #expect(
            CohereNanoFrontend.joinTranscripts(["very good", "very good indeed"]) == "very good very good indeed"
        )

        // 3-token cycle repeated 6 times at tail trims 5 duplicates (15 tokens), keeping 1 copy.
        let prefix = [10, 20, 30]
        let cycle = [101, 202, 303]
        let looped = prefix + Array(repeating: cycle, count: 6).flatMap { $0 }
        let trim = CohereNanoRuntime.detectNGramLoopTail(in: looped)
        #expect(trim == 15)

        // 5 repetitions (< 6 threshold) must not trigger false loop cutoff.
        let shortRep = prefix + Array(repeating: cycle, count: 5).flatMap { $0 }
        #expect(CohereNanoRuntime.detectNGramLoopTail(in: shortRep) == nil)
    }
}
