import CoreML
import CryptoKit
import Foundation

/// Downloads, verifies (exact byte size + streaming SHA-256), unpacks, compiles Core ML weights,
/// and pre-compiles `tokenizer.bin` for Clear Dictation's local cleanup LLM (`LFM3-1.7B LUT6/INT8`)
/// in the companion app only.
///
/// The keyboard extension never performs network downloads, `.mlpackage` compilation, or JSON
/// tokenizer parsing.
public enum LocalCleanupInstaller {
    public enum InstallError: Error, Equatable, LocalizedError {
        case releaseNotConfigured
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case insufficientDiskSpace(needed: Int64, available: Int64)
        case compileFailed(String)

        public var errorDescription: String? {
            switch self {
            case .releaseNotConfigured:
                "Clear Local model download isn't published for this build yet."
            case .badStatus(let status):
                "Clear Local download failed with HTTP \(status)."
            case .sizeMismatch(let got, let expected):
                "Downloaded \(got) bytes for Clear Local, expected \(expected)."
            case .checksumMismatch:
                "Downloaded Clear Local archive failed SHA-256 verification."
            case .invalidBundle:
                "The Clear Local model archive is missing required files."
            case .insufficientDiskSpace(let needed, _):
                "Free up at least \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) to install Clear Local."
            case .compileFailed(let message):
                "Could not compile Clear Local model: \(message)"
            }
        }
    }

    /// Manifest emitted by `export_wave2.py` / `verify_dedup_embed.py` describing tied `lm_head`
    /// embedding chunks stored inside `ClearLocalCleanup.mlpackage/Data/com.apple.CoreML/weights/weight.bin`.
    public struct EmbedDedupManifest: Codable, Equatable, Sendable {
        public struct Chunk: Codable, Equatable, Sendable {
            public let rows: Int
            public let dataMetaOffset: UInt64
            public let scaleMetaOffset: UInt64

            public init(rows: Int, dataMetaOffset: UInt64, scaleMetaOffset: UInt64) {
                self.rows = rows
                self.dataMetaOffset = dataMetaOffset
                self.scaleMetaOffset = scaleMetaOffset
            }

            enum CodingKeys: String, CodingKey {
                case rows
                case dataMetaOffset = "data_meta_offset"
                case scaleMetaOffset = "scale_meta_offset"
            }
        }

        public let version: Int
        public let source: String
        public let embedDType: String?
        public let blobDTypeCode: UInt32?
        public let vocabSize: Int
        public let hiddenSize: Int
        public let chunks: [Chunk]
        public let embedBytes: UInt64?
        public let scaleBytes: UInt64?
        public let expectedEmbedSHA256: String?
        public let expectedScalesSHA256: String?

        public init(
            version: Int = 1,
            source: String = "ClearLocalCleanup.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
            embedDType: String? = "int8",
            blobDTypeCode: UInt32? = nil,
            vocabSize: Int,
            hiddenSize: Int,
            chunks: [Chunk],
            embedBytes: UInt64? = nil,
            scaleBytes: UInt64? = nil,
            expectedEmbedSHA256: String? = nil,
            expectedScalesSHA256: String? = nil
        ) {
            self.version = version
            self.source = source
            self.embedDType = embedDType
            self.blobDTypeCode = blobDTypeCode
            self.vocabSize = vocabSize
            self.hiddenSize = hiddenSize
            self.chunks = chunks
            self.embedBytes = embedBytes
            self.scaleBytes = scaleBytes
            self.expectedEmbedSHA256 = expectedEmbedSHA256
            self.expectedScalesSHA256 = expectedScalesSHA256
        }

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

    public struct ExtractedEmbeddings: Equatable, Sendable {
        public let embedDType: LocalCleanupModelStore.EmbedDType
        public let embedURL: URL
        public let scalesURL: URL
        public let embedSHA256: String
        public let scalesSHA256: String
    }

    private static let blobMetadataSentinel: UInt32 = 0xDEAD_BEEF
    private static let milBlobDTypeFP16: UInt32 = 1
    private static let milBlobDTypeInt8: UInt32 = 4
    private static let milBlobDTypeInt4: UInt32 = 8
    private static let blobMetadataHeaderBytes: UInt64 = 24
    private static let dedupStreamBufferBytes = 256 * 1024

    /// Uncompressed archive ceiling (`2.2 GB` across up to 64 entries — safely inside non-ZIP64 4 GB limit).
    public static let archiveLimits = CohereNanoArchive.Limits(entries: 64, bytes: 2_200 << 20)
    /// Transient peak during zip + unpack + Core ML compile (~2.7 GB before deleting `.partial`
    /// and `.mlpackage`); settled on disk is ~1.40 GB.
    public static let freeSpaceNeeded: Int64 = 3_000_000_000

    public static func partialURL(
        for release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        in root: URL = LocalCleanupModelStore.modelsRoot
    ) -> URL {
        root.appendingPathComponent("\(release.asset).partial", isDirectory: false)
    }

    private static func stagingURL(in root: URL) -> URL {
        root.appendingPathComponent(".\(LocalCleanupModelStore.folderName).unpacking", isDirectory: true)
    }

    @discardableResult
    public static func install(
        release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        root: URL = LocalCleanupModelStore.modelsRoot,
        fetch: (URL) async throws -> Void,
        compile: (URL) async throws -> URL = { try await MLModel.compileModel(at: $0) },
        preparing: () -> Void = {},
        freeDiskSpace: (URL) -> Int64? = { CohereNanoModelStore.freeDiskSpaceBytes(at: $0) }
    ) async throws -> URL {
        guard release.isDownloadConfigured else {
            throw InstallError.releaseNotConfigured
        }
        let fm = FileManager.default
        try LocalCleanupModelStore.prepareRoot(root)
        let target = root.appendingPathComponent(LocalCleanupModelStore.folderName, isDirectory: true)
        let activePartialName = "\(release.asset).partial"
        if let existing = LocalCleanupModelStore.installed(in: target, release: release, requiresMarker: true),
           existing.marker == release.sha256 {
            removePartial(release: release, root: root)
            removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)
            return target
        }

        // Never delete working legacy models before the new install completes atomically:
        // check free headroom up front and reclaim legacy folders only after `.complete` is swapped in.
        let partial = partialURL(for: release, in: root)
        if let size = CohereNanoModelStore.fileSize(of: partial), size > release.bytes {
            try? fm.removeItem(at: partial)
        }
        let existingPartial = CohereNanoModelStore.fileSize(of: partial) ?? 0
        if let free = freeDiskSpace(root),
           free + existingPartial < freeSpaceNeeded {
            throw InstallError.insufficientDiskSpace(needed: freeSpaceNeeded, available: free)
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

        let staging = stagingURL(in: root)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        var partialDeleted = false
        do {
            try CohereNanoArchive.unpack(
                archive: partial,
                destination: staging,
                roots: LocalCleanupModelStore.archiveEntries,
                limits: archiveLimits
            )
            let modelPkg = staging.appendingPathComponent(LocalCleanupModelStore.modelPackageName, isDirectory: true)
            guard isDirectory(modelPkg, fm) else {
                throw InstallError.invalidBundle
            }

            let manifestURL = staging.appendingPathComponent(LocalCleanupModelStore.embedDedupManifestName)
            let hasBundledEmbedTokens =
                isRegularFile(staging.appendingPathComponent(LocalCleanupModelStore.embedTokensName), fm)
                || isRegularFile(staging.appendingPathComponent(LocalCleanupModelStore.embedTokensInt4Name), fm)
            let hasBundledEmbedScales =
                isRegularFile(staging.appendingPathComponent(LocalCleanupModelStore.embedScalesName), fm)
            if isRegularFile(manifestURL, fm) && (!hasBundledEmbedTokens || !hasBundledEmbedScales) {
                _ = try extractDedupEmbeddings(
                    manifestURL: manifestURL,
                    packageURL: modelPkg,
                    destinationDir: staging
                )
            }

            guard LocalCleanupModelStore.resolveSidecars(in: staging, fm: fm) != nil,
                  isRegularFile(staging.appendingPathComponent(LocalCleanupModelStore.tokenizerName), fm) else {
                throw InstallError.invalidBundle
            }
            try Task.checkCancellation()

            // Unpack, dedup extraction, and required-file validation succeeded: delete the archive
            // BEFORE Core ML compilation so `.zip` + `.mlpackage` + `.mlmodelc` never coexist on disk.
            try? fm.removeItem(at: partial)
            partialDeleted = true

            // Compile `.mlpackage` -> `.mlmodelc` and delete `.mlpackage` immediately to curb peak disk use.
            try await compileAndReplace(
                package: modelPkg,
                destination: staging.appendingPathComponent(release.compiledModelName, isDirectory: true),
                compile: compile,
                fm: fm
            )
            try Task.checkCancellation()

            // Pre-compile `tokenizer.json` into mmap-friendly `tokenizer.bin` so the keyboard
            // extension never parses 10 MB of JSON under Jetsam constraints. Fail install if
            // compilation fails so `.complete` is never written without `tokenizer.bin`.
            let tokenizerJSON = staging.appendingPathComponent(LocalCleanupModelStore.tokenizerName)
            let tokenizerCache = staging.appendingPathComponent(LocalCleanupModelStore.tokenizerCacheName)
            do {
                try LocalCleanupTokenizer.buildBinaryCache(fromJSONURL: tokenizerJSON, to: tokenizerCache)
            } catch {
                throw InstallError.compileFailed("Could not build tokenizer cache: \(error.localizedDescription)")
            }

            try Data(release.sha256.utf8).write(
                to: staging.appendingPathComponent(LocalCleanupModelStore.completeMarker),
                options: .atomic
            )
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
            removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)
            LocalCleanupModelStore.clearANEPlanVerification()
            LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
            LocalCleanupModelStore.makeLoadGuard().reset()
            return target
        } catch {
            try? fm.removeItem(at: staging)
            if !partialDeleted && shouldDiscardPartial(after: error) {
                try? fm.removeItem(at: partial)
            }
            throw error
        }
    }

    /// Stream-extracts `embed_tokens.{int8|int4}` and `embed_scales.fp16` directly from
    /// `ClearLocalCleanup.mlpackage/Data/com.apple.CoreML/weights/weight.bin` using bounded
    /// `FileHandle` reads, validating Core ML's 24-byte `blob_metadata` header and optional
    /// SHA-256 digests without loading `weight.bin` into RAM.
    @discardableResult
    public static func extractDedupEmbeddings(
        manifestURL: URL,
        packageURL: URL,
        destinationDir: URL
    ) throws -> ExtractedEmbeddings {
        let fm = FileManager.default
        let manifestData: Data
        let manifest: EmbedDedupManifest
        do {
            manifestData = try Data(contentsOf: manifestURL)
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

        // Prevent path traversal and pin extraction strictly to the package's `weight.bin`.
        let expectedWeightSubpath = "Data/com.apple.CoreML/weights/weight.bin"
        guard !manifest.source.isEmpty,
              !manifest.source.hasPrefix("/"),
              !manifest.source.contains(".."),
              !manifest.source.contains("\\"),
              !manifest.source.contains("\0"),
              manifest.source == expectedWeightSubpath || manifest.source.hasSuffix("/\(expectedWeightSubpath)") else {
            throw InstallError.invalidBundle
        }

        let resolvedDType: LocalCleanupModelStore.EmbedDType
        if let rawDType = manifest.embedDType {
            guard let parsed = LocalCleanupModelStore.EmbedDType(rawValue: rawDType) else {
                throw InstallError.invalidBundle
            }
            resolvedDType = parsed
        } else if let code = manifest.blobDTypeCode {
            switch code {
            case milBlobDTypeInt8: resolvedDType = .int8
            case milBlobDTypeInt4: resolvedDType = .int4
            default: throw InstallError.invalidBundle
            }
        } else {
            resolvedDType = .int8
        }

        let expectedDataDTypeCode: UInt32 = (resolvedDType == .int4) ? milBlobDTypeInt4 : milBlobDTypeInt8
        if let declaredCode = manifest.blobDTypeCode, declaredCode != expectedDataDTypeCode {
            throw InstallError.invalidBundle
        }
        if resolvedDType == .int4 && (manifest.hiddenSize % 2 != 0) {
            throw InstallError.invalidBundle
        }

        let rowDataBytes = (resolvedDType == .int4) ? (manifest.hiddenSize / 2) : manifest.hiddenSize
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
            .multipliedReportingOverflow(by: UInt64(rowDataBytes))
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

        let embedFinalURL = destinationDir.appendingPathComponent(resolvedDType.fileName, isDirectory: false)
        let scalesFinalURL = destinationDir.appendingPathComponent(LocalCleanupModelStore.embedScalesName, isDirectory: false)
        let embedTempURL = destinationDir.appendingPathComponent(".\(resolvedDType.fileName).extracting.\(UUID().uuidString)", isDirectory: false)
        let scalesTempURL = destinationDir.appendingPathComponent(".\(LocalCleanupModelStore.embedScalesName).extracting.\(UUID().uuidString)", isDirectory: false)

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
                let (chunkDataBytes, dOverflow) = UInt64(chunk.rows).multipliedReportingOverflow(by: UInt64(rowDataBytes))
                let (chunkScaleBytes, sOverflow) = UInt64(chunk.rows).multipliedReportingOverflow(by: 2)
                guard !dOverflow, !sOverflow else {
                    throw InstallError.invalidBundle
                }

                let dataPayloadOffset = try readValidatedBlobPayloadOffset(
                    from: weightHandle,
                    fileSize: weightBinSize,
                    metaOffset: chunk.dataMetaOffset,
                    expectedDType: expectedDataDTypeCode,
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

            return ExtractedEmbeddings(
                embedDType: resolvedDType,
                embedURL: embedFinalURL,
                scalesURL: scalesFinalURL,
                embedSHA256: embedDigestHex,
                scalesSHA256: scalesDigestHex
            )
        } catch {
            try? embedOutHandle?.close()
            try? scalesOutHandle?.close()
            try? fm.removeItem(at: embedTempURL)
            try? fm.removeItem(at: scalesTempURL)
            throw error
        }
    }

    /// Installs a pre-compiled local export directory (containing `model.mlmodelc` or
    /// `ClearLocalCleanup.mlmodelc`, sidecar tables, `meta.json`, and `tokenizer.json` or
    /// `tokenizer/tokenizer.json`) into the App Group container with a `tokenizer.bin` cache.
    /// Supports both `int8` and `int4` embeddings, optional sliding RoPE (`lfm2`), and extracting
    /// deduped embeddings from `.mlpackage` when `embed_dedup_manifest.json` is present.
    @discardableResult
    public static func installFromLocalDirectory(
        _ source: URL,
        root: URL = LocalCleanupModelStore.modelsRoot,
        markerTag: String = "lfm3-1.7b-mixed84"
    ) throws -> URL {
        let fm = FileManager.default
        try LocalCleanupModelStore.prepareRoot(root)
        let target = root.appendingPathComponent(LocalCleanupModelStore.folderName, isDirectory: true)
        let staging = stagingURL(in: root)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        do {
            let candidateModels = [
                LocalCleanupModelStore.fallbackCompiledModelName,
                LocalCleanupModelStore.rawExportCompiledModelName,
            ]
            guard let sourceModel = candidateModels
                .map({ source.appendingPathComponent($0, isDirectory: true) })
                .first(where: { isDirectory($0, fm) }) else {
                throw InstallError.invalidBundle
            }
            try fm.copyItem(
                at: sourceModel,
                to: staging.appendingPathComponent(LocalCleanupModelStore.fallbackCompiledModelName, isDirectory: true)
            )

            // Copy required core files (`meta.json`, full RoPE).
            let alwaysRequired = [
                LocalCleanupModelStore.metadataName,
                LocalCleanupModelStore.ropeCosFullName,
                LocalCleanupModelStore.ropeSinFullName,
            ]
            for name in alwaysRequired {
                let src = source.appendingPathComponent(name)
                guard isRegularFile(src, fm) else {
                    throw InstallError.invalidBundle
                }
                try fm.copyItem(at: src, to: staging.appendingPathComponent(name))
            }

            // Copy optional sliding RoPE and any pre-extracted embedding files (`int8`, `int4`, scales).
            let optionalSidecars = [
                LocalCleanupModelStore.ropeCosSlidingName,
                LocalCleanupModelStore.ropeSinSlidingName,
                LocalCleanupModelStore.embedTokensName,
                LocalCleanupModelStore.embedTokensInt4Name,
                LocalCleanupModelStore.embedScalesName,
            ]
            for name in optionalSidecars {
                let src = source.appendingPathComponent(name)
                if isRegularFile(src, fm) {
                    try fm.copyItem(at: src, to: staging.appendingPathComponent(name))
                }
            }

            // If embeddings aren't pre-extracted, extract from `.mlpackage` via `embed_dedup_manifest.json`.
            let hasEmbedTokens =
                isRegularFile(staging.appendingPathComponent(LocalCleanupModelStore.embedTokensName), fm)
                || isRegularFile(staging.appendingPathComponent(LocalCleanupModelStore.embedTokensInt4Name), fm)
            let hasEmbedScales =
                isRegularFile(staging.appendingPathComponent(LocalCleanupModelStore.embedScalesName), fm)
            if !hasEmbedTokens || !hasEmbedScales {
                let manifestURL = source.appendingPathComponent(LocalCleanupModelStore.embedDedupManifestName)
                let candidatePackages = [
                    source.appendingPathComponent(LocalCleanupModelStore.modelPackageName, isDirectory: true),
                    source.appendingPathComponent("model.mlpackage", isDirectory: true),
                ]
                if isRegularFile(manifestURL, fm),
                   let sourcePkg = candidatePackages.first(where: { isDirectory($0, fm) }) {
                    _ = try extractDedupEmbeddings(
                        manifestURL: manifestURL,
                        packageURL: sourcePkg,
                        destinationDir: staging
                    )
                }
            }

            guard LocalCleanupModelStore.resolveSidecars(in: staging, fm: fm) != nil else {
                throw InstallError.invalidBundle
            }

            let rootTok = source.appendingPathComponent(LocalCleanupModelStore.tokenizerName)
            let nestedTok = source
                .appendingPathComponent("tokenizer", isDirectory: true)
                .appendingPathComponent(LocalCleanupModelStore.tokenizerName)
            let srcTok: URL
            if isRegularFile(rootTok, fm) {
                srcTok = rootTok
            } else if isRegularFile(nestedTok, fm) {
                srcTok = nestedTok
            } else {
                throw InstallError.invalidBundle
            }
            let dstTok = staging.appendingPathComponent(LocalCleanupModelStore.tokenizerName)
            try fm.copyItem(at: srcTok, to: dstTok)

            let srcLicenses = source.appendingPathComponent(LocalCleanupModelStore.licensesName)
            if isRegularFile(srcLicenses, fm) {
                try fm.copyItem(at: srcLicenses, to: staging.appendingPathComponent(LocalCleanupModelStore.licensesName))
            }

            let cacheURL = staging.appendingPathComponent(LocalCleanupModelStore.tokenizerCacheName)
            try? LocalCleanupTokenizer.buildBinaryCache(fromJSONURL: dstTok, to: cacheURL)

            let marker = "\(LocalCleanupModelStore.localDevMarkerPrefix)\(markerTag)"
            try Data(marker.utf8).write(
                to: staging.appendingPathComponent(LocalCleanupModelStore.completeMarker),
                options: .atomic
            )

            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
            LocalCleanupModelStore.clearANEPlanVerification()
            LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
            LocalCleanupModelStore.makeLoadGuard().reset()
            return target
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    public static func verify(_ archive: URL, release: LocalCleanupModelStore.Release) throws {
        let got = CohereNanoModelStore.fileSize(of: archive) ?? 0
        guard got == release.bytes else {
            throw InstallError.sizeMismatch(got: got, expected: release.bytes)
        }
        guard try CohereNanoModelStore.sha256(of: archive) == release.sha256 else {
            throw InstallError.checksumMismatch
        }
    }

    public static func removePartial(
        release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        root: URL = LocalCleanupModelStore.modelsRoot
    ) {
        let fm = FileManager.default
        try? fm.removeItem(at: partialURL(for: release, in: root))
        try? fm.removeItem(at: stagingURL(in: root))
    }

    @discardableResult
    public static func remove(
        release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        root: URL = LocalCleanupModelStore.modelsRoot
    ) -> Int64 {
        let fm = FileManager.default
        let target = root.appendingPathComponent(LocalCleanupModelStore.folderName, isDirectory: true)
        let partial = partialURL(for: release, in: root)
        let staging = stagingURL(in: root)
        let freed = CohereNanoModelStore.bytesOnDisk(at: target)
            + CohereNanoModelStore.bytesOnDisk(at: staging)
            + (CohereNanoModelStore.fileSize(of: partial) ?? 0)
        try? fm.removeItem(at: target.appendingPathComponent(LocalCleanupModelStore.completeMarker))
        for url in [target, staging, partial] {
            try? fm.removeItem(at: url)
        }
        removeLegacyVersions(in: root, keepingPartialNamed: "\(release.asset).partial")
        LocalCleanupModelStore.clearANEPlanVerification()
        LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
        LocalCleanupModelStore.makeLoadGuard().reset()
        return freed
    }

    /// Removes older installed local-cleanup versions (e.g. `clear-local-v1`, `clear-local-v2`)
    /// and any stale partial archives so upgrading reclaims ~1.35 GB immediately on the user's iPhone.
    public static func removeLegacyVersions(
        in root: URL = LocalCleanupModelStore.modelsRoot,
        keepingPartialNamed currentPartialName: String = "\(LocalCleanupModelStore.release.asset).partial"
    ) {
        let fm = FileManager.default
        for legacy in LocalCleanupModelStore.legacyFolderNames {
            try? fm.removeItem(at: root.appendingPathComponent(legacy, isDirectory: true))
            try? fm.removeItem(at: root.appendingPathComponent(".\(legacy).unpacking", isDirectory: true))
        }
        if let contents = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for item in contents {
                let name = item.lastPathComponent
                if name.hasPrefix("ClearDictationLocal-") && name != currentPartialName {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    public static func fetchArchive(
        release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        to partial: URL,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws {
        guard release.isDownloadConfigured else {
            throw InstallError.releaseNotConfigured
        }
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
        let writer = LocalCleanupArchiveWriter(url: partial, offset: offset, expected: release.bytes, progress: progress)
        try await writer.run(request, session: session)
    }

    private static func shouldDiscardPartial(after error: Error) -> Bool {
        if error is CohereNanoArchive.ArchiveError {
            return true
        }
        if let installError = error as? InstallError {
            switch installError {
            case .invalidBundle, .checksumMismatch, .sizeMismatch:
                return true
            case .releaseNotConfigured, .badStatus, .insufficientDiskSpace, .compileFailed:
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

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isRegularFile(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}

private final class LocalCleanupArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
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
                let shouldResume: Bool = lock.withLock {
                    if isCancelled { return false }
                    self.continuation = continuation
                    return true
                }
                if shouldResume {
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
                failure = LocalCleanupInstaller.InstallError.badStatus(status)
                return (false, 0)
            }
            let start: Int64
            if status == 206 {
                guard offset > 0, let contentRange, contentRange.hasPrefix("bytes \(offset)-") else {
                    failure = LocalCleanupInstaller.InstallError.badStatus(416)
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
                failure = LocalCleanupInstaller.InstallError.sizeMismatch(got: next, expected: expected)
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
