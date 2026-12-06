import AVFoundation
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

    @Test("Rejects non-positive sample rate")
    func rejectsInvalidSampleRate() {
        let url = temporaryWAVURL()
        #expect(throws: AudioWAVWriterError.invalidSampleRate(0)) {
            _ = try AudioWAVWriter(url: url, sampleRate: 0)
        }
        #expect(throws: AudioWAVWriterError.invalidSampleRate(-16_000)) {
            _ = try AudioWAVWriter(url: url, sampleRate: -16_000)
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
}
