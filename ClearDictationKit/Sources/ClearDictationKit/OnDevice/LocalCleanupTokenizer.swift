import Foundation

/// Zero-dependency ByteLevel BPE tokenizer matching HuggingFace `tokenizers` (LFM3 / cl100k_base)
/// bit-for-bit, including `ignore_merges` whole-piece lookup, GPT-4 regex pre-tokenization, and
/// added-token splitting.
///
/// Supports compiling `tokenizer.json` once (in the companion app during install) into a compact,
/// read-only mmap'd `tokenizer.bin` (~10.5 MB on disk, ~20 KB dirty keyboard RAM, <1 ms load),
/// while also loading directly from `tokenizer.json` for unit tests and local dev bundles.
public final class LocalCleanupTokenizer: @unchecked Sendable {
    public enum TokenizerError: Error, LocalizedError, Equatable {
        case invalidJSON(String)
        case invalidBinaryCache(String)

        public var errorDescription: String? {
            switch self {
            case .invalidJSON(let reason):
                "Could not parse local cleanup tokenizer: \(reason)"
            case .invalidBinaryCache(let reason):
                "Could not read local cleanup tokenizer cache: \(reason)"
            }
        }
    }

    public struct AddedToken: Equatable, Sendable {
        public let id: Int32
        public let content: String
        public let utf8Bytes: [UInt8]
        public let isSpecial: Bool
    }

    private static let binaryMagic: UInt32 = 0x4B54_4443 // "CDTK"
    private static let binaryVersion: UInt32 = 1
    private static let headerSize = 96
    private static let emptyVocabSlot: Int32 = -1
    private static let emptyMergeKey: UInt64 = UInt64.max

    /// Exact LFM3 / cl100k_base pre-tokenization pattern from `tokenizer.json`.
    private static let preTokenizerPattern =
        #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#

    private let backingData: Data
    private let ignoreMerges: Bool
    public let vocabSize: Int
    public let maxTokenID: Int
    private let vocabHashCapacity: Int
    private let vocabHashMask: UInt64
    private let mergeHashCapacity: Int
    private let mergeHashMask: UInt64
    private let byteToIDOffset: Int
    private let vocabHashOffset: Int
    private let mergeHashOffset: Int
    private let decodeOffsetsOffset: Int
    private let decodeBytesOffset: Int
    private let decodeBytesLength: Int
    private let addedTokensByFirstByte: [UInt8: [AddedToken]]
    private let addedTokensByID: [Int32: AddedToken]
    private let addedTokensByContent: [String: AddedToken]
    private let preTokenizerRegex: NSRegularExpression

    public let bosTokenID: Int32
    public let eosTokenID: Int32
    public let imStartTokenID: Int32
    public let imEndTokenID: Int32
    public let endOfTextTokenID: Int32

    /// Loads the tokenizer from a pre-compiled `tokenizer.bin` (mmap'd `.mappedIfSafe`) when
    /// available, falling back cleanly to parsing `tokenizer.json` unless `requireBinaryCache`
    /// is `true` (enforced inside the keyboard extension so JSON parsing can never spike RAM).
    public convenience init(
        jsonURL: URL,
        cacheURL: URL? = nil,
        requireBinaryCache: Bool = false
    ) throws {
        if let cacheURL,
           FileManager.default.fileExists(atPath: cacheURL.path) {
            do {
                try self.init(binaryCacheURL: cacheURL)
                return
            } catch {
                if requireBinaryCache {
                    throw error
                }
                // Fall back to JSON if cache is corrupt or from an older format version.
            }
        } else if requireBinaryCache {
            throw TokenizerError.invalidBinaryCache("tokenizer.bin cache missing")
        }
        let binaryData = try autoreleasepool {
            try Self.compileBinaryData(fromJSONURL: jsonURL)
        }
        try self.init(binaryData: binaryData)
    }

    public convenience init(binaryCacheURL: URL) throws {
        let mapped = try Data(contentsOf: binaryCacheURL, options: .mappedIfSafe)
        try self.init(binaryData: mapped)
    }

    /// Compiles `tokenizer.json` into a compact mmap-friendly `tokenizer.bin` file on disk.
    /// Intended to be called once in the companion app during model installation so the keyboard
    /// extension never parses the 10 MB JSON file.
    public static func buildBinaryCache(fromJSONURL jsonURL: URL, to cacheURL: URL) throws {
        let data = try autoreleasepool {
            try compileBinaryData(fromJSONURL: jsonURL)
        }
        try data.write(to: cacheURL, options: .atomic)
    }

    private init(binaryData: Data) throws {
        guard binaryData.count >= Self.headerSize else {
            throw TokenizerError.invalidBinaryCache("header truncated")
        }
        let magic = Self.readUInt32(binaryData, at: 0)
        let version = Self.readUInt32(binaryData, at: 4)
        guard magic == Self.binaryMagic, version == Self.binaryVersion else {
            throw TokenizerError.invalidBinaryCache("unsupported format")
        }
        let flags = Self.readUInt32(binaryData, at: 8)
        let vocabSize = Int(Self.readUInt32(binaryData, at: 12))
        let maxTokenID = Int(Self.readUInt32(binaryData, at: 16))
        let vocabHashCapacity = Int(Self.readUInt32(binaryData, at: 20))
        let mergeHashCapacity = Int(Self.readUInt32(binaryData, at: 24))
        let addedTokenCount = Int(Self.readUInt32(binaryData, at: 28))
        guard let byteToIDOffset = Int(exactly: Self.readUInt64(binaryData, at: 32)),
              let vocabHashOffset = Int(exactly: Self.readUInt64(binaryData, at: 40)),
              let mergeHashOffset = Int(exactly: Self.readUInt64(binaryData, at: 48)),
              let decodeOffsetsOffset = Int(exactly: Self.readUInt64(binaryData, at: 56)),
              let decodeBytesOffset = Int(exactly: Self.readUInt64(binaryData, at: 64)),
              let decodeBytesLength = Int(exactly: Self.readUInt64(binaryData, at: 72)),
              let addedTokensOffset = Int(exactly: Self.readUInt64(binaryData, at: 80)),
              let totalByteLength = Int(exactly: Self.readUInt64(binaryData, at: 88)) else {
            throw TokenizerError.invalidBinaryCache("section offset overflow")
        }

        func sectionFits(offset: Int, byteLength: Int, alignment: Int) -> Bool {
            guard offset >= Self.headerSize,
                  byteLength >= 0,
                  (offset % alignment) == 0 else { return false }
            let (end, overflow) = offset.addingReportingOverflow(byteLength)
            return !overflow && end <= binaryData.count
        }
        func mulFits(_ count: Int, _ stride: Int) -> Int? {
            guard count >= 0, stride >= 0 else { return nil }
            let (prod, overflow) = count.multipliedReportingOverflow(by: stride)
            return overflow ? nil : prod
        }

        guard totalByteLength == binaryData.count,
              vocabSize > 0,
              vocabHashCapacity > 0, (vocabHashCapacity & (vocabHashCapacity - 1)) == 0,
              mergeHashCapacity > 0, (mergeHashCapacity & (mergeHashCapacity - 1)) == 0,
              let vocabHashBytes = mulFits(vocabHashCapacity, 4),
              let mergeHashBytes = mulFits(mergeHashCapacity, 16),
              let decodeOffsetsCount = vocabSize.addingReportingOverflow(1).overflow ? nil : vocabSize + 1,
              let decodeOffsetsBytes = mulFits(decodeOffsetsCount, 4),
              let minAddedTokenBytes = mulFits(addedTokenCount, 7),
              sectionFits(offset: byteToIDOffset, byteLength: 256 * 4, alignment: 4),
              sectionFits(offset: vocabHashOffset, byteLength: vocabHashBytes, alignment: 4),
              sectionFits(offset: mergeHashOffset, byteLength: mergeHashBytes, alignment: 8),
              sectionFits(offset: decodeOffsetsOffset, byteLength: decodeOffsetsBytes, alignment: 4),
              sectionFits(offset: decodeBytesOffset, byteLength: decodeBytesLength, alignment: 1),
              sectionFits(offset: addedTokensOffset, byteLength: minAddedTokenBytes, alignment: 1) else {
            throw TokenizerError.invalidBinaryCache("section bounds invalid")
        }

        // Parse small added-token table (~20 KB).
        var byFirstByte: [UInt8: [AddedToken]] = [:]
        var byID: [Int32: AddedToken] = [:]
        var byContent: [String: AddedToken] = [:]
        byID.reserveCapacity(addedTokenCount)
        byContent.reserveCapacity(addedTokenCount)

        var cursor = addedTokensOffset
        for _ in 0..<addedTokenCount {
            guard cursor + 7 <= binaryData.count else {
                throw TokenizerError.invalidBinaryCache("added token table truncated")
            }
            let id = Int32(bitPattern: Self.readUInt32(binaryData, at: cursor))
            let isSpecial = binaryData[cursor + 4] != 0
            let byteLen = Int(Self.readUInt16(binaryData, at: cursor + 5))
            cursor += 7
            guard cursor + byteLen <= binaryData.count else {
                throw TokenizerError.invalidBinaryCache("added token bytes truncated")
            }
            let bytes = Array(binaryData[cursor..<(cursor + byteLen)])
            cursor += byteLen
            guard let content = String(bytes: bytes, encoding: .utf8), !bytes.isEmpty else {
                continue
            }
            let token = AddedToken(id: id, content: content, utf8Bytes: bytes, isSpecial: isSpecial)
            byFirstByte[bytes[0], default: []].append(token)
            byID[id] = token
            byContent[content] = token
        }
        for key in byFirstByte.keys {
            byFirstByte[key]?.sort { $0.utf8Bytes.count > $1.utf8Bytes.count }
        }

        self.backingData = binaryData
        self.ignoreMerges = (flags & 1) != 0
        self.vocabSize = vocabSize
        self.maxTokenID = maxTokenID
        self.vocabHashCapacity = vocabHashCapacity
        self.vocabHashMask = UInt64(vocabHashCapacity - 1)
        self.mergeHashCapacity = mergeHashCapacity
        self.mergeHashMask = UInt64(mergeHashCapacity - 1)
        self.byteToIDOffset = byteToIDOffset
        self.vocabHashOffset = vocabHashOffset
        self.mergeHashOffset = mergeHashOffset
        self.decodeOffsetsOffset = decodeOffsetsOffset
        self.decodeBytesOffset = decodeBytesOffset
        self.decodeBytesLength = decodeBytesLength
        self.addedTokensByFirstByte = byFirstByte
        self.addedTokensByID = byID
        self.addedTokensByContent = byContent
        self.preTokenizerRegex = try NSRegularExpression(pattern: Self.preTokenizerPattern, options: [])

        self.bosTokenID = byContent["<|startoftext|>"]?.id ?? 124_894
        self.endOfTextTokenID = byContent["<|endoftext|>"]?.id ?? 124_895
        self.imStartTokenID = byContent["<|im_start|>"]?.id ?? 124_899
        self.imEndTokenID = byContent["<|im_end|>"]?.id ?? 124_900
        self.eosTokenID = self.imEndTokenID
    }

    public func tokenID(forAddedToken content: String) -> Int32? {
        addedTokensByContent[content]?.id
    }

    /// Encodes `text` into exact LFM3 token IDs without adding extra BOS/EOS tokens
    /// (matching `tokenizer.encode(text, add_special_tokens=False)`).
    public func encode(_ text: String) -> [Int32] {
        guard !text.isEmpty else { return [] }
        var output: [Int32] = []
        output.reserveCapacity(max(16, text.utf8.count / 3))

        let utf8 = Array(text.utf8)
        let n = utf8.count
        var segmentStart = 0
        var i = 0

        while i < n {
            if let candidates = addedTokensByFirstByte[utf8[i]] {
                var matched: AddedToken?
                for candidate in candidates {
                    let len = candidate.utf8Bytes.count
                    guard i + len <= n else { continue }
                    var same = true
                    for k in 0..<len where utf8[i + k] != candidate.utf8Bytes[k] {
                        same = false
                        break
                    }
                    if same {
                        matched = candidate
                        break
                    }
                }
                if let matched {
                    if i > segmentStart {
                        let segment = String(decoding: utf8[segmentStart..<i], as: UTF8.self)
                        encodeOrdinarySegment(segment, into: &output)
                    }
                    output.append(matched.id)
                    i += matched.utf8Bytes.count
                    segmentStart = i
                    continue
                }
            }
            i += 1
        }

        if segmentStart < n {
            let segment = segmentStart == 0
                ? text
                : String(decoding: utf8[segmentStart..<n], as: UTF8.self)
            encodeOrdinarySegment(segment, into: &output)
        }
        return output
    }

    /// Decodes token IDs into a UTF-8 string (matching `tokenizer.decode(ids, skip_special_tokens: ...)`).
    public func decode(_ ids: [Int32], skipSpecialTokens: Bool = true) -> String {
        let bytes = decodedUTF8Bytes(for: ids, skipSpecialTokens: skipSpecialTokens)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Decodes a growing streaming token prefix without emitting trailing U+FFFD replacement
    /// characters when a multi-byte UTF-8 sequence (e.g. em-dash or emoji) splits across tokens.
    public func decodeStreamingPrefix(_ ids: [Int32], skipSpecialTokens: Bool = true) -> String {
        var bytes = decodedUTF8Bytes(for: ids, skipSpecialTokens: skipSpecialTokens)
        let trimCount = Self.incompleteTrailingUTF8ByteCount(in: bytes)
        if trimCount > 0 {
            bytes.removeLast(trimCount)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func decodedUTF8Bytes(for ids: [Int32], skipSpecialTokens: Bool) -> [UInt8] {
        guard !ids.isEmpty else { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(ids.count * 4)

        backingData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let offsetsPtr = base.advanced(by: decodeOffsetsOffset).assumingMemoryBound(to: Int32.self)
            let bytesPtr = base.advanced(by: decodeBytesOffset).assumingMemoryBound(to: UInt8.self)

            for id in ids {
                if let added = addedTokensByID[id] {
                    if !skipSpecialTokens || !added.isSpecial {
                        out.append(contentsOf: added.utf8Bytes)
                    }
                    continue
                }
                let idx = Int(id)
                if idx >= 0 && idx < vocabSize {
                    let start = Int(Int32(littleEndian: offsetsPtr[idx]))
                    let end = Int(Int32(littleEndian: offsetsPtr[idx + 1]))
                    if start >= 0 && end >= start && end <= decodeBytesLength {
                        let count = end - start
                        if count > 0 {
                            out.append(contentsOf: UnsafeBufferPointer(start: bytesPtr.advanced(by: start), count: count))
                        }
                    }
                }
            }
        }
        return out
    }

    private func encodeOrdinarySegment(_ segment: String, into output: inout [Int32]) {
        let nsText = segment as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = preTokenizerRegex.matches(in: segment, options: [], range: fullRange)
        guard !matches.isEmpty else { return }

        var workIDs: [Int32] = []
        workIDs.reserveCapacity(32)
        var pieceBytes: [UInt8] = []
        pieceBytes.reserveCapacity(32)

        backingData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let byteToIDPtr = base.advanced(by: byteToIDOffset).assumingMemoryBound(to: Int32.self)
            let vocabHashPtr = base.advanced(by: vocabHashOffset).assumingMemoryBound(to: Int32.self)
            let mergeHashPtr = base.advanced(by: mergeHashOffset).assumingMemoryBound(to: UInt64.self)
            let offsetsPtr = base.advanced(by: decodeOffsetsOffset).assumingMemoryBound(to: Int32.self)
            let bytesPtr = base.advanced(by: decodeBytesOffset).assumingMemoryBound(to: UInt8.self)

            for match in matches {
                guard match.range.length > 0,
                      let swiftRange = Range(match.range, in: segment) else { continue }
                let piece = segment[swiftRange]
                pieceBytes.removeAll(keepingCapacity: true)
                pieceBytes.append(contentsOf: piece.utf8)
                guard !pieceBytes.isEmpty else { continue }

                if ignoreMerges,
                   let wholeID = lookupWholeVocab(
                       pieceBytes,
                       vocabHashPtr: vocabHashPtr,
                       offsetsPtr: offsetsPtr,
                       bytesPtr: bytesPtr
                   ) {
                    output.append(wholeID)
                    continue
                }

                if pieceBytes.count == 1 {
                    output.append(Int32(littleEndian: byteToIDPtr[Int(pieceBytes[0])]))
                    continue
                }

                workIDs.removeAll(keepingCapacity: true)
                for b in pieceBytes {
                    workIDs.append(Int32(littleEndian: byteToIDPtr[Int(b)]))
                }

                while workIDs.count >= 2 {
                    var bestRank = UInt32.max
                    var bestA: Int32 = 0
                    var bestB: Int32 = 0
                    var bestMerged: Int32 = 0

                    for j in 0..<(workIDs.count - 1) {
                        let a = workIDs[j]
                        let b = workIDs[j + 1]
                        if let (rank, merged) = lookupMerge(a: a, b: b, mergeHashPtr: mergeHashPtr),
                           rank < bestRank {
                            bestRank = rank
                            bestA = a
                            bestB = b
                            bestMerged = merged
                        }
                    }

                    guard bestRank != UInt32.max else { break }

                    var writeIdx = 0
                    var readIdx = 0
                    let count = workIDs.count
                    while readIdx < count {
                        if readIdx + 1 < count && workIDs[readIdx] == bestA && workIDs[readIdx + 1] == bestB {
                            workIDs[writeIdx] = bestMerged
                            writeIdx += 1
                            readIdx += 2
                        } else {
                            workIDs[writeIdx] = workIDs[readIdx]
                            writeIdx += 1
                            readIdx += 1
                        }
                    }
                    workIDs.removeLast(count - writeIdx)
                }

                output.append(contentsOf: workIDs)
            }
        }
    }

    @inline(__always)
    private func lookupWholeVocab(
        _ bytes: [UInt8],
        vocabHashPtr: UnsafePointer<Int32>,
        offsetsPtr: UnsafePointer<Int32>,
        bytesPtr: UnsafePointer<UInt8>
    ) -> Int32? {
        let len = bytes.count
        var slot = Self.fnv1a64(bytes) & vocabHashMask
        let maxProbes = Int(vocabHashMask) + 1
        for _ in 0..<maxProbes {
            let candidate = Int32(littleEndian: vocabHashPtr[Int(slot)])
            if candidate == Self.emptyVocabSlot {
                return nil
            }
            let idx = Int(candidate)
            if idx >= 0 && idx < vocabSize {
                let start = Int(Int32(littleEndian: offsetsPtr[idx]))
                let end = Int(Int32(littleEndian: offsetsPtr[idx + 1]))
                if start >= 0 && end >= start && end <= decodeBytesLength && end - start == len {
                    var same = true
                    for k in 0..<len where bytesPtr[start + k] != bytes[k] {
                        same = false
                        break
                    }
                    if same {
                        return candidate
                    }
                }
            }
            slot = (slot &+ 1) & vocabHashMask
        }
        return nil
    }

    @inline(__always)
    private func lookupMerge(
        a: Int32,
        b: Int32,
        mergeHashPtr: UnsafePointer<UInt64>
    ) -> (rank: UInt32, merged: Int32)? {
        let key = (UInt64(UInt32(bitPattern: a)) << 32) | UInt64(UInt32(bitPattern: b))
        var slot = Self.mix64(key) & mergeHashMask
        let maxProbes = Int(mergeHashMask) + 1
        for _ in 0..<maxProbes {
            let baseIdx = Int(slot) * 2
            let storedKey = UInt64(littleEndian: mergeHashPtr[baseIdx])
            if storedKey == Self.emptyMergeKey {
                return nil
            }
            if storedKey == key {
                let val = UInt64(littleEndian: mergeHashPtr[baseIdx + 1])
                let rank = UInt32(val >> 32)
                let merged = Int32(bitPattern: UInt32(val & 0xFFFF_FFFF))
                return (rank, merged)
            }
            slot = (slot &+ 1) & mergeHashMask
        }
        return nil
    }

    // MARK: - JSON -> Compact Binary Compiler

    private static func compileBinaryData(fromJSONURL url: URL) throws -> Data {
        let jsonData = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocabAny = model["vocab"] as? [String: Any],
              let mergesAny = model["merges"] as? [Any] else {
            throw TokenizerError.invalidJSON("missing model.vocab or model.merges")
        }

        let ignoreMerges = (model["ignore_merges"] as? Bool) ?? false

        var vocab: [String: Int32] = [:]
        vocab.reserveCapacity(vocabAny.count)
        var maxBaseID: Int32 = -1
        for (token, rawID) in vocabAny {
            guard let idNum = rawID as? NSNumber else { continue }
            let id = idNum.int32Value
            guard id >= 0 else { continue }
            vocab[token] = id
            if id > maxBaseID {
                maxBaseID = id
            }
        }
        let vocabSize = Int(maxBaseID) + 1
        guard vocabSize > 0 else {
            throw TokenizerError.invalidJSON("empty vocab")
        }

        // Build GPT-2 byte-level unicode <-> raw byte bijection.
        let (byteToChar, charToByte) = makeByteLevelTables()

        // Map all 256 raw bytes to their single-byte token IDs.
        var byteToID = [Int32](repeating: 0, count: 256)
        for b in 0..<256 {
            let s = String(byteToChar[b])
            guard let id = vocab[s] else {
                throw TokenizerError.invalidJSON("missing single-byte vocab entry for byte \(b)")
            }
            byteToID[b] = id
        }

        // Build dense raw-UTF8 decode table for 0..<vocabSize.
        var tokensByID = [String](repeating: "", count: vocabSize)
        for (tok, id) in vocab {
            tokensByID[Int(id)] = tok
        }

        var decodeOffsets = [Int32](repeating: 0, count: vocabSize + 1)
        var decodeBytes: [UInt8] = []
        decodeBytes.reserveCapacity(vocabSize * 8)

        for id in 0..<vocabSize {
            decodeOffsets[id] = Int32(decodeBytes.count)
            let piece = tokensByID[id]
            for scalar in piece.unicodeScalars {
                if let byte = charToByte[scalar] {
                    decodeBytes.append(byte)
                } else {
                    // Fallback if any non-ByteLevel token exists in vocab.
                    decodeBytes.append(contentsOf: String(scalar).utf8)
                }
            }
        }
        decodeOffsets[vocabSize] = Int32(decodeBytes.count)

        // Build open-addressed whole-vocab hash table for O(1) `ignore_merges` lookup.
        let vocabHashCapacity = nextPowerOfTwo(max(512, vocabSize * 2))
        let vocabMask = UInt64(vocabHashCapacity - 1)
        var vocabHash = [Int32](repeating: emptyVocabSlot, count: vocabHashCapacity)
        for id in 0..<vocabSize {
            let start = Int(decodeOffsets[id])
            let end = Int(decodeOffsets[id + 1])
            guard end > start else { continue }
            var slot = fnv1a64Slice(decodeBytes, start: start, end: end) & vocabMask
            while vocabHash[Int(slot)] != emptyVocabSlot {
                slot = (slot &+ 1) & vocabMask
            }
            vocabHash[Int(slot)] = Int32(id)
        }

        // Build open-addressed integer-ID merge hash table: (idA << 32 | idB) -> (rank << 32 | mergedID).
        let mergeHashCapacity = nextPowerOfTwo(max(1024, (mergesAny.count * 5) / 3))
        let mergeMask = UInt64(mergeHashCapacity - 1)
        var mergeHash = [UInt64](repeating: emptyMergeKey, count: mergeHashCapacity * 2)

        for (rankIdx, rawMerge) in mergesAny.enumerated() {
            let left: String
            let right: String
            if let pair = rawMerge as? [String], pair.count == 2 {
                left = pair[0]
                right = pair[1]
            } else if let line = rawMerge as? String, let spaceIdx = line.firstIndex(of: " ") {
                left = String(line[..<spaceIdx])
                right = String(line[line.index(after: spaceIdx)...])
            } else {
                continue
            }
            guard let idA = vocab[left],
                  let idB = vocab[right],
                  let mergedID = vocab[left + right] else {
                continue
            }
            let key = (UInt64(UInt32(bitPattern: idA)) << 32) | UInt64(UInt32(bitPattern: idB))
            let val = (UInt64(UInt32(rankIdx)) << 32) | UInt64(UInt32(bitPattern: mergedID))
            var slot = mix64(key) & mergeMask
            while true {
                let baseIdx = Int(slot) * 2
                let existing = mergeHash[baseIdx]
                if existing == emptyMergeKey {
                    mergeHash[baseIdx] = key
                    mergeHash[baseIdx + 1] = val
                    break
                }
                if existing == key {
                    // Keep the earliest (lowest) rank if duplicate merges appear.
                    break
                }
                slot = (slot &+ 1) & mergeMask
            }
        }

        // Collect added tokens.
        var maxTokenID = maxBaseID
        var addedList: [AddedToken] = []
        if let addedAny = root["added_tokens"] as? [[String: Any]] {
            addedList.reserveCapacity(addedAny.count)
            for item in addedAny {
                guard let idNum = item["id"] as? NSNumber,
                      let content = item["content"] as? String,
                      !content.isEmpty else { continue }
                let id = idNum.int32Value
                let isSpecial = (item["special"] as? Bool) ?? false
                let utf8Bytes = Array(content.utf8)
                guard utf8Bytes.count <= Int(UInt16.max) else { continue }
                addedList.append(AddedToken(id: id, content: content, utf8Bytes: utf8Bytes, isSpecial: isSpecial))
                if id > maxTokenID {
                    maxTokenID = id
                }
            }
        }

        // Assemble aligned binary payload.
        let byteToIDOffset = align8(headerSize)
        let vocabHashOffset = align8(byteToIDOffset + byteToID.count * 4)
        let mergeHashOffset = align8(vocabHashOffset + vocabHash.count * 4)
        let decodeOffsetsOffset = align8(mergeHashOffset + mergeHash.count * 8)
        let decodeBytesOffset = align8(decodeOffsetsOffset + decodeOffsets.count * 4)
        let addedTokensOffset = align8(decodeBytesOffset + decodeBytes.count)

        var addedSerialized = Data()
        for tok in addedList {
            appendUInt32(&addedSerialized, UInt32(bitPattern: tok.id))
            addedSerialized.append(tok.isSpecial ? 1 : 0)
            appendUInt16(&addedSerialized, UInt16(tok.utf8Bytes.count))
            addedSerialized.append(contentsOf: tok.utf8Bytes)
        }
        let totalByteLength = addedTokensOffset + addedSerialized.count

        var out = Data()
        out.reserveCapacity(totalByteLength)

        // Header (96 bytes)
        appendUInt32(&out, binaryMagic)
        appendUInt32(&out, binaryVersion)
        appendUInt32(&out, ignoreMerges ? 1 : 0)
        appendUInt32(&out, UInt32(vocabSize))
        appendUInt32(&out, UInt32(maxTokenID))
        appendUInt32(&out, UInt32(vocabHashCapacity))
        appendUInt32(&out, UInt32(mergeHashCapacity))
        appendUInt32(&out, UInt32(addedList.count))
        appendUInt64(&out, UInt64(byteToIDOffset))
        appendUInt64(&out, UInt64(vocabHashOffset))
        appendUInt64(&out, UInt64(mergeHashOffset))
        appendUInt64(&out, UInt64(decodeOffsetsOffset))
        appendUInt64(&out, UInt64(decodeBytesOffset))
        appendUInt64(&out, UInt64(decodeBytes.count))
        appendUInt64(&out, UInt64(addedTokensOffset))
        appendUInt64(&out, UInt64(totalByteLength))

        padTo(&out, byteToIDOffset)
        appendInt32Array(&out, byteToID)

        padTo(&out, vocabHashOffset)
        appendInt32Array(&out, vocabHash)

        padTo(&out, mergeHashOffset)
        appendUInt64Array(&out, mergeHash)

        padTo(&out, decodeOffsetsOffset)
        appendInt32Array(&out, decodeOffsets)

        padTo(&out, decodeBytesOffset)
        out.append(contentsOf: decodeBytes)

        padTo(&out, addedTokensOffset)
        out.append(addedSerialized)

        return out
    }

    private static func makeByteLevelTables() -> ([UnicodeScalar], [UnicodeScalar: UInt8]) {
        var bs: [Int] = []
        bs.reserveCapacity(256)
        bs.append(contentsOf: 33...126)
        bs.append(contentsOf: 161...172)
        bs.append(contentsOf: 174...255)
        var cs = bs
        var extra = 0
        for b in 0..<256 where !bs.contains(b) {
            bs.append(b)
            cs.append(256 + extra)
            extra += 1
        }
        var byteToChar = [UnicodeScalar](repeating: UnicodeScalar(0)!, count: 256)
        var charToByte: [UnicodeScalar: UInt8] = [:]
        charToByte.reserveCapacity(256)
        for (b, c) in zip(bs, cs) {
            let scalar = UnicodeScalar(c)!
            byteToChar[b] = scalar
            charToByte[scalar] = UInt8(b)
        }
        return (byteToChar, charToByte)
    }

    private static func incompleteTrailingUTF8ByteCount(in bytes: [UInt8]) -> Int {
        let count = bytes.count
        guard count > 0 else { return 0 }
        let checkLimit = min(4, count)
        var back = 1
        while back <= checkLimit {
            let b = bytes[count - back]
            if (b & 0x80) == 0 {
                // ASCII byte: complete sequence.
                return 0
            }
            if (b & 0xC0) == 0xC0 {
                // Leading byte of a multi-byte UTF-8 sequence.
                let expectedLength: Int
                if (b & 0xE0) == 0xC0 {
                    expectedLength = 2
                } else if (b & 0xF0) == 0xE0 {
                    expectedLength = 3
                } else if (b & 0xF8) == 0xF0 {
                    expectedLength = 4
                } else {
                    return 0
                }
                return back < expectedLength ? back : 0
            }
            back += 1
        }
        return 0
    }

    @inline(__always)
    private static func fnv1a64(_ bytes: [UInt8]) -> UInt64 {
        var h: UInt64 = 14_695_981_039_346_656_037
        for b in bytes {
            h ^= UInt64(b)
            h &*= 1_099_511_628_211
        }
        return h
    }

    @inline(__always)
    private static func fnv1a64Slice(_ bytes: [UInt8], start: Int, end: Int) -> UInt64 {
        var h: UInt64 = 14_695_981_039_346_656_037
        for i in start..<end {
            h ^= UInt64(bytes[i])
            h &*= 1_099_511_628_211
        }
        return h
    }

    @inline(__always)
    private static func mix64(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    private static func nextPowerOfTwo(_ n: Int) -> Int {
        var v = 1
        while v < n { v <<= 1 }
        return v
    }

    private static func align8(_ n: Int) -> Int {
        (n + 7) & ~7
    }

    private static func padTo(_ data: inout Data, _ target: Int) {
        if data.count < target {
            data.append(contentsOf: repeatElement(UInt8(0), count: target - data.count))
        }
    }

    private static func appendUInt16(_ data: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ data: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64(_ data: inout Data, _ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendInt32Array(_ data: inout Data, _ values: [Int32]) {
        let little = values.map(\.littleEndian)
        little.withUnsafeBytes { data.append(contentsOf: $0) }
    }

    private static func appendUInt64Array(_ data: inout Data, _ values: [UInt64]) {
        let little = values.map(\.littleEndian)
        little.withUnsafeBytes { data.append(contentsOf: $0) }
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        data.withUnsafeBytes { raw in
            UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        data.withUnsafeBytes { raw in
            UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        }
    }
}
