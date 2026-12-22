// Adapted from Hex (https://github.com/anomalyco/hex)
// Copyright (c) 2026 Christopher Langton — MIT License.
// See THIRD_PARTY_NOTICES.md for full license terms.

import CoreML
import CryptoKit
import Foundation

/// Downloads, verifies (exact byte size + streaming SHA-256), unpacks, and compiles
/// Cohere Transcribe 2.0 Nano Core ML bundles in the companion app only.
/// The keyboard extension never performs network downloads or `.mlpackage` compilation.
public enum CohereNanoInstaller {
    public enum InstallError: Error, Equatable, LocalizedError {
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case insufficientDiskSpace(needed: Int64, available: Int64)
        case compileFailed(String)

        public var errorDescription: String? {
            switch self {
            case .badStatus(let status):
                "Model download failed with HTTP \(status)."
            case .sizeMismatch(let got, let expected):
                "Downloaded \(got) bytes for Cohere Nano, expected \(expected)."
            case .checksumMismatch:
                "Downloaded Cohere Nano archive failed SHA-256 verification."
            case .invalidBundle:
                "The downloaded Cohere Nano archive is missing required files."
            case .insufficientDiskSpace(let needed, _):
                "Free up at least \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) to install Cohere Nano."
            case .compileFailed(let message):
                "Could not compile Core ML model: \(message)"
            }
        }
    }

    private struct EmbedDedupManifest: Decodable {
        struct Chunk: Decodable {
            let rows: Int
            let dataMetaOffset: UInt64
            let scaleMetaOffset: UInt64

            enum CodingKeys: String, CodingKey {
                case rows
                case dataMetaOffset = "data_meta_offset"
                case scaleMetaOffset = "scale_meta_offset"
            }
        }

        let version: Int
        let source: String
        let embedDType: String?
        let blobDTypeCode: UInt32?
        let vocabSize: Int
        let hiddenSize: Int
        let chunks: [Chunk]
        let embedBytes: UInt64?
        let scaleBytes: UInt64?
        let expectedEmbedSHA256: String?
        let expectedScalesSHA256: String?

        enum CodingKeys: String, CodingKey {
            case version
            case source
            case embedDType = "embed_dtype"
            case blobDTypeCode = "blob_dtype_code"
            case vocabSize = "vocab_size"
            case hiddenSize = "hidden_size"
            case chunks
            case embedBytes = "embed_bytes"
            case scaleBytes = "scale_bytes"
            case expectedEmbedSHA256 = "expected_embed_sha256"
            case expectedScalesSHA256 = "expected_scales_sha256"
        }
    }

    private static let blobMetadataSentinel: UInt32 = 0xDEAD_BEEF
    private static let milBlobDTypeFP16: UInt32 = 1
    private static let milBlobDTypeInt8: UInt32 = 4
    private static let blobMetadataHeaderBytes: UInt64 = 24
    private static let dedupStreamBufferBytes = 256 * 1024

    public static let archiveLimits = CohereNanoArchive.Limits(entries: 64, bytes: 600 << 20)
    /// Transient peak during unpack + Core ML compile is ~1.06 GB; settled on disk is ~390 MB.
    public static let freeSpaceNeeded: Int64 = 1_200_000_000

    public static func partialURL(
        for release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        in root: URL = CohereNanoModelStore.modelsRoot
    ) -> URL {
        root.appendingPathComponent("\(release.asset).partial", isDirectory: false)
    }

    private static func stagingURL(in root: URL) -> URL {
        root.appendingPathComponent(".\(CohereNanoModelStore.folderName).unpacking", isDirectory: true)
    }

    @discardableResult
    public static func install(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        root: URL = CohereNanoModelStore.modelsRoot,
        fetch: (URL) async throws -> Void,
        compile: (URL) async throws -> URL = { try await MLModel.compileModel(at: $0) },
        preparing: () -> Void = {},
        freeDiskSpace: (URL) -> Int64? = { CohereNanoModelStore.freeDiskSpaceBytes(at: $0) }
    ) async throws -> URL {
        let fm = FileManager.default
        try CohereNanoModelStore.prepareRoot(root)
        let target = root.appendingPathComponent(CohereNanoModelStore.folderName, isDirectory: true)
        let partial = partialURL(for: release, in: root)
        let activePartialName = partial.lastPathComponent
        if CohereNanoModelStore.installed(in: target, release: release, requiresMarker: true) != nil {
            removePartial(release: release, root: root)
            removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)
            return target
        }

        // Purge any abandoned staging folder from an interrupted install before assessing headroom.
        let staging = stagingURL(in: root)
        try? fm.removeItem(at: staging)

        if let size = CohereNanoModelStore.fileSize(of: partial), size > release.bytes {
            try? fm.removeItem(at: partial)
        }
        let existingPartial = CohereNanoModelStore.fileSize(of: partial) ?? 0
        if let free = freeDiskSpace(root),
           free + existingPartial < freeSpaceNeeded {
            let reclaimableLegacy = legacyBytesOnDisk(in: root, keepingPartialNamed: activePartialName)
            if reclaimableLegacy > 0, free + existingPartial + reclaimableLegacy >= freeSpaceNeeded {
                // Reclaim retired v1 storage up front only when needed to fit the v2 upgrade.
                removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)
            } else {
                throw InstallError.insufficientDiskSpace(needed: freeSpaceNeeded, available: free)
            }
        }

        do {
            try await fetch(partial)
        } catch let installError as InstallError {
            switch installError {
            case .badStatus(416), .sizeMismatch:
                try? fm.removeItem(at: partial)
            default:
                break
            }
            throw installError
        }
        try Task.checkCancellation()
        preparing()
        do {
            try verify(partial, release: release)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }

        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try CohereNanoArchive.unpack(
                archive: partial,
                destination: staging,
                roots: CohereNanoModelStore.archiveEntries,
                limits: archiveLimits
            )
            let encPkg = staging.appendingPathComponent(CohereNanoModelStore.encoderPackageName, isDirectory: true)
            let decPkg = staging.appendingPathComponent(CohereNanoModelStore.decoderPackageName, isDirectory: true)
            guard isDirectory(encPkg, fm), isDirectory(decPkg, fm) else {
                throw InstallError.invalidBundle
            }

            let manifestURL = staging.appendingPathComponent(CohereNanoModelStore.embedDedupManifestName)
            let hasBundledEmbedTokens = isRegularFile(
                staging.appendingPathComponent(CohereNanoModelStore.embedTokensName),
                fm
            )
            let hasBundledEmbedScales = isRegularFile(
                staging.appendingPathComponent(CohereNanoModelStore.embedScalesName),
                fm
            )
            if isRegularFile(manifestURL, fm) && (!hasBundledEmbedTokens || !hasBundledEmbedScales) {
                try extractDedupEmbeddings(
                    manifestURL: manifestURL,
                    packageURL: decPkg,
                    destinationDir: staging
                )
                try? fm.removeItem(at: manifestURL)
            }

            guard CohereNanoModelStore.requiredFiles.allSatisfy({
                isRegularFile(staging.appendingPathComponent($0), fm)
            }) else {
                throw InstallError.invalidBundle
            }
            try Task.checkCancellation()

            // Compile each package and delete its raw .mlpackage immediately to limit peak disk use.
            try await compileAndReplace(
                package: encPkg,
                destination: staging.appendingPathComponent(release.compiledEncoderName, isDirectory: true),
                compile: compile,
                fm: fm
            )
            try Task.checkCancellation()
            try await compileAndReplace(
                package: decPkg,
                destination: staging.appendingPathComponent(release.compiledDecoderName, isDirectory: true),
                compile: compile,
                fm: fm
            )
            try Task.checkCancellation()

            // Write `.complete` inside staging before atomically replacing target.
            try Data(release.sha256.utf8).write(
                to: staging.appendingPathComponent(CohereNanoModelStore.completeMarker),
                options: .atomic
            )
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
            try? fm.removeItem(at: partial)
            removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)
            if root.standardizedFileURL == CohereNanoModelStore.modelsRoot.standardizedFileURL {
                CohereNanoModelStore.clearANEPlanVerification()
                CohereNanoModelStore.clearKeyboardRuntimeWarmup()
                CohereNanoLoadGuard().reset()
            }
            return target
        } catch {
            try? fm.removeItem(at: staging)
            if Self.shouldDiscardPartial(after: error) {
                try? fm.removeItem(at: partial)
            }
            throw error
        }
    }

    private static func shouldDiscardPartial(after error: Error) -> Bool {
        if error is CohereNanoArchive.ArchiveError {
            return true
        }
        if let installError = error as? InstallError {
            switch installError {
            case .invalidBundle, .checksumMismatch, .sizeMismatch:
                return true
            case .badStatus, .insufficientDiskSpace, .compileFailed:
                return false
            }
        }
        return false
    }

    private static func compileAndReplace(
        package: URL,
        destination: URL,
        compile: (URL) async throws -> URL,
        fm: FileManager
    ) async throws {
        let compiled: URL
        do {
            compiled = try await compile(package)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw InstallError.compileFailed(error.localizedDescription)
        }
        do {
            try fm.moveItem(at: compiled, to: destination)
        } catch {
            try? fm.removeItem(at: compiled)
            throw error
        }
        try fm.removeItem(at: package)
    }

    public static func verify(_ archive: URL, release: CohereNanoModelStore.Release) throws {
        let got = CohereNanoModelStore.fileSize(of: archive) ?? 0
        guard got == release.bytes else {
            throw InstallError.sizeMismatch(got: got, expected: release.bytes)
        }
        guard try CohereNanoModelStore.sha256(of: archive) == release.sha256 else {
            throw InstallError.checksumMismatch
        }
    }

    public static func removePartial(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        root: URL = CohereNanoModelStore.modelsRoot
    ) {
        let fm = FileManager.default
        try? fm.removeItem(at: partialURL(for: release, in: root))
        try? fm.removeItem(at: stagingURL(in: root))
    }

    @discardableResult
    public static func remove(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        root: URL = CohereNanoModelStore.modelsRoot
    ) -> Int64 {
        let fm = FileManager.default
        let target = root.appendingPathComponent(CohereNanoModelStore.folderName, isDirectory: true)
        let partial = partialURL(for: release, in: root)
        let staging = stagingURL(in: root)
        let freed = CohereNanoModelStore.bytesOnDisk(at: target)
            + CohereNanoModelStore.bytesOnDisk(at: staging)
            + (CohereNanoModelStore.fileSize(of: partial) ?? 0)
            + legacyBytesOnDisk(in: root, keepingPartialNamed: nil)
        try? fm.removeItem(at: target.appendingPathComponent(CohereNanoModelStore.completeMarker))
        for url in [target, staging, partial] {
            try? fm.removeItem(at: url)
        }
        removeLegacyVersions(in: root, keepingPartialNamed: nil)
        if root.standardizedFileURL == CohereNanoModelStore.modelsRoot.standardizedFileURL {
            CohereNanoModelStore.clearANEPlanVerification()
            CohereNanoModelStore.clearKeyboardRuntimeWarmup()
            CohereNanoLoadGuard().reset()
        }
        return freed
    }

    /// Removes only retired Cohere Nano bundles (e.g. `cohere-nano-v1`) and stale `.partial`
    /// archives while preserving any active v2 partial download.
    @discardableResult
    public static func removeLegacyOnly(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        root: URL = CohereNanoModelStore.modelsRoot
    ) -> Int64 {
        let activePartialName = partialURL(for: release, in: root).lastPathComponent
        let freed = legacyBytesOnDisk(in: root, keepingPartialNamed: activePartialName)
        removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)
        return freed
    }

    /// Removes older installed Cohere Nano versions (e.g. `cohere-nano-v1`) and stale partial
    /// archives so upgrading reclaims ~440 MB on the user's iPhone.
    public static func removeLegacyVersions(
        in root: URL = CohereNanoModelStore.modelsRoot,
        keepingPartialNamed currentPartialName: String? = "\(CohereNanoModelStore.release.asset).partial"
    ) {
        let fm = FileManager.default
        for legacy in CohereNanoModelStore.legacyFolderNames {
            try? fm.removeItem(at: root.appendingPathComponent(legacy, isDirectory: true))
            try? fm.removeItem(at: root.appendingPathComponent(".\(legacy).unpacking", isDirectory: true))
        }
        if let contents = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for item in contents {
                let name = item.lastPathComponent
                if name.hasPrefix("CohereTranscribe2Nano-"),
                   name.hasSuffix(".partial"),
                   name != currentPartialName {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    private static func legacyBytesOnDisk(
        in root: URL,
        keepingPartialNamed currentPartialName: String?
    ) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for legacy in CohereNanoModelStore.legacyFolderNames {
            total += CohereNanoModelStore.bytesOnDisk(at: root.appendingPathComponent(legacy, isDirectory: true))
            total += CohereNanoModelStore.bytesOnDisk(at: root.appendingPathComponent(".\(legacy).unpacking", isDirectory: true))
        }
        if let contents = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for item in contents {
                let name = item.lastPathComponent
                if name.hasPrefix("CohereTranscribe2Nano-"),
                   name.hasSuffix(".partial"),
                   name != currentPartialName {
                    total += CohereNanoModelStore.fileSize(of: item) ?? 0
                }
            }
        }
        return total
    }

    /// Stream-extracts `embed_tokens_16384x1024_i8.bin` and `embed_scales_16384_f16.bin` directly
    /// from `ClearSpeechDecoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin` using bounded
    /// `FileHandle` reads, validating Core ML's 24-byte `blob_metadata` headers and SHA-256 digests.
    private static func extractDedupEmbeddings(
        manifestURL: URL,
        packageURL: URL,
        destinationDir: URL
    ) throws {
        let fm = FileManager.default
        let manifest: EmbedDedupManifest
        do {
            let manifestData = try Data(contentsOf: manifestURL)
            manifest = try JSONDecoder().decode(EmbedDedupManifest.self, from: manifestData)
        } catch {
            throw InstallError.invalidBundle
        }

        guard manifest.version == 1,
              manifest.vocabSize > 0,
              manifest.hiddenSize > 0,
              !manifest.chunks.isEmpty else {
            throw InstallError.invalidBundle
        }

        let expectedWeightSubpath = "Data/com.apple.CoreML/weights/weight.bin"
        guard !manifest.source.isEmpty,
              !manifest.source.hasPrefix("/"),
              !manifest.source.contains(".."),
              !manifest.source.contains("\\"),
              !manifest.source.contains("\0"),
              manifest.source == expectedWeightSubpath || manifest.source.hasSuffix("/\(expectedWeightSubpath)") else {
            throw InstallError.invalidBundle
        }

        if let rawDType = manifest.embedDType, rawDType != "int8" {
            throw InstallError.invalidBundle
        }
        if let declaredCode = manifest.blobDTypeCode, declaredCode != milBlobDTypeInt8 {
            throw InstallError.invalidBundle
        }

        var totalRows = 0
        for chunk in manifest.chunks {
            guard chunk.rows > 0 else { throw InstallError.invalidBundle }
            let (nextRows, overflow) = totalRows.addingReportingOverflow(chunk.rows)
            guard !overflow else { throw InstallError.invalidBundle }
            totalRows = nextRows
        }
        guard totalRows == manifest.vocabSize else {
            throw InstallError.invalidBundle
        }

        let (expectedTotalEmbedBytes, embedMulOverflow) = UInt64(manifest.vocabSize)
            .multipliedReportingOverflow(by: UInt64(manifest.hiddenSize))
        let (expectedTotalScaleBytes, scaleMulOverflow) = UInt64(manifest.vocabSize)
            .multipliedReportingOverflow(by: 2)
        guard !embedMulOverflow, !scaleMulOverflow else {
            throw InstallError.invalidBundle
        }
        if let declaredEmbedBytes = manifest.embedBytes, declaredEmbedBytes != expectedTotalEmbedBytes {
            throw InstallError.invalidBundle
        }
        if let declaredScaleBytes = manifest.scaleBytes, declaredScaleBytes != expectedTotalScaleBytes {
            throw InstallError.invalidBundle
        }

        func validatedSHA256Hex(_ raw: String?) throws -> String? {
            guard let raw else { return nil }
            let lower = raw.lowercased()
            guard lower.count == 64, lower.allSatisfy(\.isHexDigit) else {
                throw InstallError.invalidBundle
            }
            return lower
        }
        let expectedEmbedSHA = try validatedSHA256Hex(manifest.expectedEmbedSHA256)
        let expectedScalesSHA = try validatedSHA256Hex(manifest.expectedScalesSHA256)

        let weightBinURL = packageURL.appendingPathComponent(expectedWeightSubpath, isDirectory: false)
        guard isRegularFile(weightBinURL, fm) else {
            throw InstallError.invalidBundle
        }

        let weightHandle = try FileHandle(forReadingFrom: weightBinURL)
        defer { try? weightHandle.close() }
        let weightBinSize = try weightHandle.seekToEnd()

        let embedFinalURL = destinationDir.appendingPathComponent(CohereNanoModelStore.embedTokensName, isDirectory: false)
        let scalesFinalURL = destinationDir.appendingPathComponent(CohereNanoModelStore.embedScalesName, isDirectory: false)
        let embedTempURL = destinationDir.appendingPathComponent(".\(CohereNanoModelStore.embedTokensName).extracting.\(UUID().uuidString)", isDirectory: false)
        let scalesTempURL = destinationDir.appendingPathComponent(".\(CohereNanoModelStore.embedScalesName).extracting.\(UUID().uuidString)", isDirectory: false)

        try? fm.removeItem(at: embedTempURL)
        try? fm.removeItem(at: scalesTempURL)
        guard fm.createFile(atPath: embedTempURL.path, contents: nil),
              fm.createFile(atPath: scalesTempURL.path, contents: nil) else {
            throw InstallError.invalidBundle
        }

        var embedOutHandle: FileHandle?
        var scalesOutHandle: FileHandle?
        do {
            embedOutHandle = try FileHandle(forWritingTo: embedTempURL)
            scalesOutHandle = try FileHandle(forWritingTo: scalesTempURL)

            var embedHasher = SHA256()
            var scalesHasher = SHA256()
            var totalEmbedWritten: UInt64 = 0
            var totalScaleWritten: UInt64 = 0

            for chunk in manifest.chunks {
                try Task.checkCancellation()
                let (chunkDataBytes, dOverflow) = UInt64(chunk.rows)
                    .multipliedReportingOverflow(by: UInt64(manifest.hiddenSize))
                let (chunkScaleBytes, sOverflow) = UInt64(chunk.rows)
                    .multipliedReportingOverflow(by: 2)
                guard !dOverflow, !sOverflow else {
                    throw InstallError.invalidBundle
                }

                let dataPayloadOffset = try readValidatedBlobPayloadOffset(
                    from: weightHandle,
                    fileSize: weightBinSize,
                    metaOffset: chunk.dataMetaOffset,
                    expectedDType: milBlobDTypeInt8,
                    expectedSizeBytes: chunkDataBytes
                )
                try streamCopyBlob(
                    from: weightHandle,
                    offset: dataPayloadOffset,
                    byteCount: chunkDataBytes,
                    to: embedOutHandle!,
                    hasher: &embedHasher
                )
                totalEmbedWritten += chunkDataBytes

                let scalePayloadOffset = try readValidatedBlobPayloadOffset(
                    from: weightHandle,
                    fileSize: weightBinSize,
                    metaOffset: chunk.scaleMetaOffset,
                    expectedDType: milBlobDTypeFP16,
                    expectedSizeBytes: chunkScaleBytes
                )
                try streamCopyBlob(
                    from: weightHandle,
                    offset: scalePayloadOffset,
                    byteCount: chunkScaleBytes,
                    to: scalesOutHandle!,
                    hasher: &scalesHasher
                )
                totalScaleWritten += chunkScaleBytes
            }

            try embedOutHandle?.close()
            embedOutHandle = nil
            try scalesOutHandle?.close()
            scalesOutHandle = nil

            guard totalEmbedWritten == expectedTotalEmbedBytes,
                  totalScaleWritten == expectedTotalScaleBytes else {
                throw InstallError.invalidBundle
            }

            let embedDigestHex = embedHasher.finalize().map { String(format: "%02x", $0) }.joined()
            let scalesDigestHex = scalesHasher.finalize().map { String(format: "%02x", $0) }.joined()

            if let expectedEmbedSHA, embedDigestHex != expectedEmbedSHA {
                throw InstallError.checksumMismatch
            }
            if let expectedScalesSHA, scalesDigestHex != expectedScalesSHA {
                throw InstallError.checksumMismatch
            }

            if fm.fileExists(atPath: embedFinalURL.path) {
                _ = try fm.replaceItemAt(embedFinalURL, withItemAt: embedTempURL)
            } else {
                try fm.moveItem(at: embedTempURL, to: embedFinalURL)
            }
            if fm.fileExists(atPath: scalesFinalURL.path) {
                _ = try fm.replaceItemAt(scalesFinalURL, withItemAt: scalesTempURL)
            } else {
                try fm.moveItem(at: scalesTempURL, to: scalesFinalURL)
            }
        } catch {
            try? embedOutHandle?.close()
            try? scalesOutHandle?.close()
            try? fm.removeItem(at: embedTempURL)
            try? fm.removeItem(at: scalesTempURL)
            throw error
        }
    }

    private static func readValidatedBlobPayloadOffset(
        from handle: FileHandle,
        fileSize: UInt64,
        metaOffset: UInt64,
        expectedDType: UInt32,
        expectedSizeBytes: UInt64
    ) throws -> UInt64 {
        guard metaOffset <= fileSize,
              fileSize - metaOffset >= blobMetadataHeaderBytes else {
            throw InstallError.invalidBundle
        }
        try handle.seek(toOffset: metaOffset)
        guard let header = try handle.read(upToCount: Int(blobMetadataHeaderBytes)),
              header.count == Int(blobMetadataHeaderBytes) else {
            throw InstallError.invalidBundle
        }
        let (sentinel, dtype, sizeBytes, payloadOffset) = header.withUnsafeBytes { raw -> (UInt32, UInt32, UInt64, UInt64) in
            let s = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            let d = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let sz = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            let off = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            return (s, d, sz, off)
        }
        guard sentinel == blobMetadataSentinel,
              dtype == expectedDType,
              sizeBytes == expectedSizeBytes,
              payloadOffset <= fileSize,
              sizeBytes <= fileSize - payloadOffset else {
            throw InstallError.invalidBundle
        }
        return payloadOffset
    }

    private static func streamCopyBlob(
        from src: FileHandle,
        offset: UInt64,
        byteCount: UInt64,
        to dst: FileHandle,
        hasher: inout SHA256
    ) throws {
        try src.seek(toOffset: offset)
        var remaining = byteCount
        while remaining > 0 {
            try Task.checkCancellation()
            let readLen = Int(min(remaining, UInt64(dedupStreamBufferBytes)))
            let readCount = try autoreleasepool { () throws -> Int in
                guard let chunk = try src.read(upToCount: readLen), !chunk.isEmpty else {
                    throw InstallError.invalidBundle
                }
                hasher.update(data: chunk)
                try dst.write(contentsOf: chunk)
                return chunk.count
            }
            remaining -= UInt64(readCount)
        }
    }

    public static func fetchArchive(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        to partial: URL,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws {
        let offset = CohereNanoModelStore.fileSize(of: partial) ?? 0
        guard offset < release.bytes else {
            progress(release.bytes, release.bytes)
            return
        }
        var request = URLRequest(url: release.downloadURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        let writer = CohereNanoArchiveWriter(url: partial, offset: offset, expected: release.bytes, progress: progress)
        try await writer.run(request, session: session)
    }

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isRegularFile(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}

private final class CohereNanoArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let offset: Int64
    private let expected: Int64
    private let progress: @Sendable (Int64, Int64) -> Void
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var lastReported: Int64 = -1
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?
    private var isCancelled = false

    init(url: URL, offset: Int64, expected: Int64, progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.url = url
        self.offset = offset
        self.expected = expected
        self.progress = progress
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        }
    }

    func run(_ request: URLRequest, session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let shouldResumeTask: Bool = lock.withLock {
                    if isCancelled {
                        return false
                    }
                    self.continuation = continuation
                    return true
                }
                if shouldResumeTask {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            lock.withLock { isCancelled = true }
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let httpResponse = response as? HTTPURLResponse
        let status = httpResponse?.statusCode ?? (response.url?.isFileURL == true ? 200 : 0)
        let contentRange = httpResponse?.value(forHTTPHeaderField: "Content-Range")
        let opened: (Bool, Int64) = lock.withLock {
            guard status == 200 || status == 206 else {
                failure = CohereNanoInstaller.InstallError.badStatus(status)
                return (false, 0)
            }
            let start: Int64
            if status == 206 {
                guard offset > 0, let contentRange, contentRange.hasPrefix("bytes \(offset)-") else {
                    failure = CohereNanoInstaller.InstallError.badStatus(416)
                    return (false, 0)
                }
                start = offset
            } else {
                start = 0
            }
            do {
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: UInt64(start))
                _ = try handle.seekToEnd()
                written = start
                lastReported = start
                self.handle = handle
                return (true, start)
            } catch {
                failure = error
                return (false, 0)
            }
        }
        if opened.0 && opened.1 > 0 {
            progress(opened.1, expected)
        }
        completionHandler(opened.0 ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (report, shouldCancel): (Int64?, Bool) = lock.withLock {
            guard failure == nil, let handle else { return (nil, false) }
            let next = written + Int64(data.count)
            guard next <= expected else {
                failure = CohereNanoInstaller.InstallError.sizeMismatch(got: next, expected: expected)
                try? handle.close()
                self.handle = nil
                return (nil, true)
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                failure = error
                try? handle.close()
                self.handle = nil
                return (nil, true)
            }
            written = next
            let step = max(Int64(1), expected / 200)
            guard written - lastReported >= step || written == expected else { return (nil, false) }
            lastReported = written
            return (written, false)
        }
        if shouldCancel {
            dataTask.cancel()
        } else if let report {
            progress(report, expected)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result): (CheckedContinuation<Void, Error>?, Error?) = lock.withLock {
            try? handle?.close()
            handle = nil
            let continuation = self.continuation
            self.continuation = nil
            return (continuation, failure ?? error)
        }
        if let result {
            continuation?.resume(throwing: result)
        } else {
            continuation?.resume()
        }
    }
}
