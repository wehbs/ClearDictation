import AudioToolbox
import AVFAudio
import Foundation

/// Encodes PCM WAV recordings into compact 32 kbps MPEG-4 AAC (`.m4a`) audio
/// using Apple's native AudioToolbox hardware codec (~10× smaller than 16 kHz PCM WAV
/// with `kAudioFilePropertyReserveDuration = 0` to eliminate 20+ KB of empty MP4 `free` padding
/// on short dictations).
public enum AudioM4AEncoder {
    public struct EncodedAudio: Sendable, Equatable {
        public let data: Data
        public let mimeType: String
        public let fileExtension: String

        public init(data: Data, mimeType: String, fileExtension: String) {
            self.data = data
            self.mimeType = mimeType
            self.fileExtension = fileExtension
        }
    }

    /// Encodes `wavURL` to 32 kbps mono AAC `.m4a` (`audio/mp4`), falling back cleanly to the
    /// raw WAV bytes (`audio/wav`) if AAC encoding fails on an unusual input format.
    public static func encodeForUpload(wavURL: URL, bitRate: Int = 32_000) throws -> EncodedAudio {
        if let m4aData = try? encodeToM4A(wavURL: wavURL, bitRate: bitRate), !m4aData.isEmpty {
            return EncodedAudio(data: m4aData, mimeType: "audio/mp4", fileExtension: "m4a")
        }
        let wavData = try Data(contentsOf: wavURL)
        return EncodedAudio(data: wavData, mimeType: "audio/wav", fileExtension: "wav")
    }

    public static func encodeToM4A(wavURL: URL, bitRate: Int = 32_000) throws -> Data {
        let inputFile = try AVAudioFile(forReading: wavURL)
        let inputFormat = inputFile.processingFormat
        let targetSampleRate = inputFormat.sampleRate >= 16_000 ? 16_000.0 : max(8_000.0, inputFormat.sampleRate)

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleardictation-upload-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: targetSampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var audioFileID: AudioFileID?
        let createStatus = AudioFileCreateWithURL(
            tempURL as CFURL,
            kAudioFileM4AType,
            &outDesc,
            .eraseFile,
            &audioFileID
        )
        guard createStatus == noErr, let audioFileID else {
            throw NSError(domain: "ClearDictation.AudioM4AEncoder", code: Int(createStatus))
        }

        // Disable CoreAudio's default ~24 KB `free` atom reservation so short clips stay tiny.
        var reserveDuration: Float64 = 0.0
        _ = AudioFileSetProperty(
            audioFileID,
            kAudioFilePropertyReserveDuration,
            UInt32(MemoryLayout<Float64>.size),
            &reserveDuration
        )

        var extFile: ExtAudioFileRef?
        let wrapStatus = ExtAudioFileWrapAudioFileID(audioFileID, true, &extFile)
        guard wrapStatus == noErr, let extFile else {
            AudioFileClose(audioFileID)
            throw NSError(domain: "ClearDictation.AudioM4AEncoder", code: Int(wrapStatus))
        }

        var clientDesc = inputFormat.streamDescription.pointee
        let clientStatus = ExtAudioFileSetProperty(
            extFile,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientDesc
        )
        guard clientStatus == noErr else {
            ExtAudioFileDispose(extFile)
            AudioFileClose(audioFileID)
            throw NSError(domain: "ClearDictation.AudioM4AEncoder", code: Int(clientStatus))
        }

        // Configure target AAC bitrate on the underlying AudioConverter.
        var converter: AudioConverterRef?
        var converterSize = UInt32(MemoryLayout<AudioConverterRef?>.size)
        if ExtAudioFileGetProperty(extFile, kExtAudioFileProperty_AudioConverter, &converterSize, &converter) == noErr,
           let converter
        {
            var encodedBitRate = UInt32(max(16_000, bitRate))
            _ = AudioConverterSetProperty(
                converter,
                kAudioConverterEncodeBitRate,
                UInt32(MemoryLayout<UInt32>.size),
                &encodedBitRate
            )
            var nullConfig: UnsafeRawPointer?
            _ = ExtAudioFileSetProperty(
                extFile,
                kExtAudioFileProperty_ConverterConfig,
                UInt32(MemoryLayout<UnsafeRawPointer?>.size),
                &nullConfig
            )
        }

        let readCapacity: AVAudioFrameCount = 8192
        guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: readCapacity) else {
            ExtAudioFileDispose(extFile)
            AudioFileClose(audioFileID)
            throw NSError(domain: "ClearDictation.AudioM4AEncoder", code: 2)
        }

        var writeError: OSStatus = noErr
        while inputFile.framePosition < inputFile.length {
            let remaining = AVAudioFrameCount(min(Int64(readCapacity), inputFile.length - inputFile.framePosition))
            guard remaining > 0 else { break }
            buffer.frameLength = 0
            try inputFile.read(into: buffer, frameCount: remaining)
            if buffer.frameLength == 0 { break }
            let st = ExtAudioFileWrite(extFile, buffer.frameLength, buffer.audioBufferList)
            if st != noErr {
                writeError = st
                break
            }
        }

        // Dispose ExtAudioFile first to flush trailing AAC frames, then close AudioFileID to finalize `moov`.
        ExtAudioFileDispose(extFile)
        AudioFileClose(audioFileID)

        guard writeError == noErr else {
            throw NSError(domain: "ClearDictation.AudioM4AEncoder", code: Int(writeError))
        }
        return try Data(contentsOf: tempURL)
    }
}
