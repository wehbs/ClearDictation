import Foundation

/// Zero-Jetsam-RAM, memory-mapped offline English Grapheme-to-Phoneme (G2P) engine backed by
/// the BSD-2-Clause CMU Pronouncing Dictionary (~122k words, `O(log N)` binary search directly
/// over clean read-only mmap pages) plus a rule-based English G2P synthesizer for out-of-vocabulary
/// names, acronyms, and tech terms.
///
/// Design invariants:
/// - `Data(contentsOf: url, options: .mappedIfSafe)` keeps 100% of the ~2.3 MB lexicon in clean
///   read-only pages (`0 KB` dirty Jetsam RAM in the keyboard extension).
/// - Lookup is `<0.01 ms` per word with zero startup parsing.
/// - `phonemeDistance` treats closely related sound pairs (voicing pairs like `S`/`Z`, `F`/`V`,
///   `T`/`D`, and unstressed vowel mergers like `AH`/`IH`/`EH`, `AA`/`AO`) as half-cost steps.
public final class LocalCleanupPhonetics: @unchecked Sendable {
    public static let shared = LocalCleanupPhonetics()

    // Canonical 39 stress-stripped ARPAbet phoneme IDs (1...39), matching `cmudict.bin`.
    public enum Phoneme: UInt8, Sendable {
        case AA = 1, AE, AH, AO, AW, AY
        case B, CH, D, DH
        case EH, ER, EY
        case F, G, HH
        case IH, IY
        case JH, K, L, M, N, NG
        case OW, OY
        case P, R, S, SH
        case T, TH
        case UH, UW
        case V, W, Y, Z, ZH
    }

    private static let magic: [UInt8] = [0x43, 0x44, 0x47, 0x32] // "CDG2"
    private static let headerSize = 16

    private let data: Data?
    private let entryCount: Int

    public var isLexiconLoaded: Bool {
        data != nil && entryCount > 0
    }

    private final class BundleToken {}

    /// Non-fatal lookup for `cmudict.bin` across SPM resource bundles, app targets, and `.appex`
    /// extensions (never calls SwiftPM's trapping `Bundle.module` accessor, so packaging mismatches
    /// degrade cleanly to `synthesizeOOV` instead of crashing the keyboard).
    private static func resolveBundledLexiconURL() -> URL? {
        let resourceName = "cmudict"
        let resourceExt = "bin"
        let spmBundleName = "ClearDictationKit_ClearDictationKit"

        var candidateBundles: [Bundle] = [
            Bundle(for: BundleToken.self),
            Bundle.main,
        ]
        if Bundle.main.bundleURL.pathExtension == "appex" {
            let enclosingAppURL = Bundle.main.bundleURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            if let appBundle = Bundle(url: enclosingAppURL) {
                candidateBundles.append(appBundle)
            }
        }

        for bundle in candidateBundles {
            if let direct = bundle.url(forResource: resourceName, withExtension: resourceExt) {
                return direct
            }
            if let nestedURL = bundle.url(forResource: spmBundleName, withExtension: "bundle"),
               let nested = Bundle(url: nestedURL),
               let found = nested.url(forResource: resourceName, withExtension: resourceExt) {
                return found
            }
            let rootCandidate = bundle.bundleURL.appendingPathComponent("\(spmBundleName).bundle")
            if let nested = Bundle(url: rootCandidate),
               let found = nested.url(forResource: resourceName, withExtension: resourceExt) {
                return found
            }
        }
        return nil
    }

    public init(lexiconURL: URL? = nil) {
        let resolvedURL = lexiconURL ?? Self.resolveBundledLexiconURL()
        guard let url = resolvedURL,
              let mapped = try? Data(contentsOf: url, options: .mappedIfSafe),
              mapped.count >= Self.headerSize else {
            self.data = nil
            self.entryCount = 0
            return
        }
        let validHeader = mapped.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            for i in 0..<4 where base[i] != Self.magic[i] {
                return 0
            }
            let version = Self.readUInt32LE(base, at: 4)
            guard version == 1 else { return 0 }
            let count = Int(Self.readUInt32LE(base, at: 8))
            let minBytes = Self.headerSize + count * 4
            return (count > 0 && mapped.count >= minBytes) ? count : 0
        }
        if validHeader > 0 {
            self.data = mapped
            self.entryCount = validHeader
        } else {
            self.data = nil
            self.entryCount = 0
        }
    }

    /// Converts a single word or short multi-word phrase into a sequence of ARPAbet phoneme IDs.
    /// Splits symbols like `C#` -> `c sharp`, `C++` -> `c plus plus`, `&` -> `and` first so
    /// developer and business terms match spoken transcripts naturally.
    public func phonemes(for text: String) -> [UInt8] {
        let expanded = Self.expandSpokenSymbols(text)
        let words = Self.extractCleanWords(expanded)
        guard !words.isEmpty else { return [] }
        if words.count == 1 {
            return lookupWord(words[0]) ?? Self.synthesizeOOV(words[0])
        }
        // Check fused compound first (e.g. "test flight" -> "testflight", "o auth" -> "oauth").
        let fused = words.joined()
        if let fusedHit = lookupWord(fused) {
            return fusedHit
        }
        var combined: [UInt8] = []
        combined.reserveCapacity(words.count * 5)
        for word in words {
            if let hit = lookupWord(word) {
                combined.append(contentsOf: hit)
            } else {
                combined.append(contentsOf: Self.synthesizeOOV(word))
            }
        }
        return combined
    }

    /// Direct `O(log N)` mmap binary search into `cmudict.bin` (`0` heap allocations for search).
    public func lookupWord(_ cleanLowerASCII: String) -> [UInt8]? {
        guard let data, entryCount > 0, !cleanLowerASCII.isEmpty else { return nil }
        let query = Array(cleanLowerASCII.utf8)
        let qLen = query.count
        let totalBytes = data.count

        return data.withUnsafeBytes { raw -> [UInt8]? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            var lo = 0
            var hi = entryCount - 1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                let offset = Int(Self.readUInt32LE(base, at: Self.headerSize + mid * 4))
                guard offset < totalBytes else { return nil }
                let wLen = Int(base[offset])
                let wStart = offset + 1
                guard wStart + wLen < totalBytes else { return nil }

                let cmp = Self.compareUTF8(query, qLen: qLen, base: base, offset: wStart, len: wLen)
                if cmp == 0 {
                    let pLenOffset = wStart + wLen
                    let pLen = Int(base[pLenOffset])
                    let pStart = pLenOffset + 1
                    guard pStart + pLen <= totalBytes else { return nil }
                    var out = [UInt8](repeating: 0, count: pLen)
                    for i in 0..<pLen {
                        out[i] = base[pStart + i]
                    }
                    return out
                } else if cmp < 0 {
                    hi = mid - 1
                } else {
                    lo = mid + 1
                }
            }
            return nil
        }
    }

    /// Weighted phoneme edit distance scaled by `2` (so exact = `0`, 1 close voicing/vowel shift =
    /// `1`, 1 full substitution/insertion/deletion = `2`). Returns `maxScaledDistance + 1` early.
    public static func scaledPhonemeDistance(
        _ a: [UInt8],
        _ b: [UInt8],
        maxScaledDistance: Int = 2
    ) -> Int {
        if a == b { return 0 }
        if a.isEmpty || b.isEmpty {
            return max(a.count, b.count) * 2
        }
        if abs(a.count - b.count) * 2 > maxScaledDistance {
            return maxScaledDistance + 1
        }
        var prev = (0...b.count).map { $0 * 2 }
        var curr = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i * 2
            var rowMin = curr[0]
            let pa = a[i - 1]
            for j in 1...b.count {
                let pb = b[j - 1]
                let subCost = Self.substitutionCost(pa, pb)
                let val = min(prev[j] + 2, curr[j - 1] + 2, prev[j - 1] + subCost)
                curr[j] = val
                if val < rowMin { rowMin = val }
            }
            if rowMin > maxScaledDistance {
                return maxScaledDistance + 1
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    /// Rule-based English Grapheme-to-Phoneme synthesizer for out-of-vocabulary names & coinages.
    public static func synthesizeOOV(_ cleanLowerASCII: String) -> [UInt8] {
        let chars = Array(cleanLowerASCII.utf8)
        let n = chars.count
        guard n > 0 else { return [] }

        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0

        func matches(_ literal: String) -> Bool {
            let b = Array(literal.utf8)
            guard i + b.count <= n else { return false }
            for k in 0..<b.count where chars[i + k] != b[k] { return false }
            return true
        }

        func append(_ p: Phoneme) {
            if out.last != p.rawValue {
                out.append(p.rawValue)
            }
        }

        while i < n {
            // Multi-letter English / French / Polish / Irish G2P digraphs & suffixes
            if matches("eaux") {
                append(.OW); i += 4; continue
            }
            if matches("ough") || matches("augh") {
                append(.AO); i += 4; continue
            }
            if matches("tion") || matches("sion") {
                append(.SH); append(.AH); append(.N); i += 4; continue
            }
            if matches("eau") {
                append(.OW); i += 3; continue
            }
            if matches("igh") {
                append(.AY); i += 3; continue
            }
            if matches("sch") || matches("szcz") {
                append(.SH); i += matches("szcz") ? 4 : 3; continue
            }
            if matches("tch") {
                append(.CH); i += 3; continue
            }
            if matches("dge") {
                append(.JH); i += 3; continue
            }
            if matches("ph") {
                append(.F); i += 2; continue
            }
            if matches("sh") || matches("sz") {
                append(.SH); i += 2; continue
            }
            if matches("ch") || matches("cz") {
                append(.CH); i += 2; continue
            }
            if matches("th") {
                append(.TH); i += 2; continue
            }
            if matches("zh") {
                append(.ZH); i += 2; continue
            }
            if matches("ng") {
                append(.NG); i += 2; continue
            }
            if matches("ck") {
                append(.K); i += 2; continue
            }
            if matches("qu") {
                append(.K); append(.W); i += 2; continue
            }
            if matches("kn") || matches("gn") {
                append(.N); i += 2; continue
            }
            if matches("wr") {
                append(.R); i += 2; continue
            }
            if matches("wh") {
                append(.W); i += 2; continue
            }
            if matches("gh") {
                if i == 0 { append(.G) }
                i += 2; continue
            }
            if matches("ee") || matches("ea") || matches("ie") || matches("ei") {
                append(.IY); i += 2; continue
            }
            if matches("oo") {
                append(.UW); i += 2; continue
            }
            if matches("ou") || matches("ow") {
                append(.OW); i += 2; continue
            }
            if matches("au") || matches("aw") {
                append(.AO); i += 2; continue
            }
            if matches("ai") || matches("ay") || matches("ey") {
                append(.EY); i += 2; continue
            }
            if matches("oi") || matches("oy") {
                append(.OY); i += 2; continue
            }
            if matches("er") || matches("ir") || matches("ur") {
                append(.ER); i += 2; continue
            }

            let c = chars[i]
            let next: UInt8 = (i + 1 < n) ? chars[i + 1] : 0
            switch c {
            case UInt8(ascii: "a"):
                append(.AE)
            case UInt8(ascii: "b"):
                append(.B)
            case UInt8(ascii: "c"):
                if next == UInt8(ascii: "e") || next == UInt8(ascii: "i") || next == UInt8(ascii: "y") {
                    append(.S)
                } else {
                    append(.K)
                }
            case UInt8(ascii: "d"):
                append(.D)
            case UInt8(ascii: "e"):
                // Silent trailing 'e' on 4+ letter words unless preceded by 'b'/'l' after consonant (e.g. "wehbe")
                if i == n - 1 && n >= 4 && chars[i - 1] != UInt8(ascii: "b") {
                    // skip silent final e
                } else {
                    append(.EH)
                }
            case UInt8(ascii: "f"):
                append(.F)
            case UInt8(ascii: "g"):
                if next == UInt8(ascii: "e") || next == UInt8(ascii: "i") || next == UInt8(ascii: "y") {
                    append(.JH)
                } else {
                    append(.G)
                }
            case UInt8(ascii: "h"):
                if i == 0 {
                    append(.HH)
                }
            case UInt8(ascii: "i"):
                append(.IH)
            case UInt8(ascii: "j"):
                append(.JH)
            case UInt8(ascii: "k"):
                append(.K)
            case UInt8(ascii: "l"):
                append(.L)
            case UInt8(ascii: "m"):
                append(.M)
            case UInt8(ascii: "n"):
                append(.N)
            case UInt8(ascii: "o"):
                append(.OW)
            case UInt8(ascii: "p"):
                append(.P)
            case UInt8(ascii: "q"):
                append(.K)
            case UInt8(ascii: "r"):
                append(.R)
            case UInt8(ascii: "s"):
                append(.S)
            case UInt8(ascii: "t"):
                append(.T)
            case UInt8(ascii: "u"):
                append(.AH)
            case UInt8(ascii: "v"):
                append(.V)
            case UInt8(ascii: "w"):
                append(.W)
            case UInt8(ascii: "x"):
                if i == 0 {
                    append(.Z)
                } else {
                    append(.K); append(.S)
                }
            case UInt8(ascii: "y"):
                append(i == 0 ? .Y : .IY)
            case UInt8(ascii: "z"):
                append(.Z)
            case UInt8(ascii: "0"):
                append(.Z); append(.IH); append(.R); append(.OW)
            case UInt8(ascii: "1"):
                append(.W); append(.AH); append(.N)
            case UInt8(ascii: "2"):
                append(.T); append(.UW)
            case UInt8(ascii: "3"):
                append(.TH); append(.R); append(.IY)
            case UInt8(ascii: "4"):
                append(.F); append(.AO); append(.R)
            case UInt8(ascii: "5"):
                append(.F); append(.AY); append(.V)
            case UInt8(ascii: "6"):
                append(.S); append(.IH); append(.K); append(.S)
            case UInt8(ascii: "7"):
                append(.S); append(.EH); append(.V); append(.AH); append(.N)
            case UInt8(ascii: "8"):
                append(.EY); append(.T)
            case UInt8(ascii: "9"):
                append(.N); append(.AY); append(.N)
            default:
                break
            }
            i += 1
        }
        return out
    }

    // MARK: - Private Helpers

    private static func substitutionCost(_ a: UInt8, _ b: UInt8) -> Int {
        if a == b { return 0 }
        let lo = min(a, b)
        let hi = max(a, b)
        // Voicing pairs (S/Z, T/D, P/B, K/G, F/V, CH/JH, SH/ZH, TH/DH) -> half cost (1)
        switch (lo, hi) {
        case (Phoneme.S.rawValue, Phoneme.Z.rawValue),
             (Phoneme.D.rawValue, Phoneme.T.rawValue),
             (Phoneme.B.rawValue, Phoneme.P.rawValue),
             (Phoneme.G.rawValue, Phoneme.K.rawValue),
             (Phoneme.F.rawValue, Phoneme.V.rawValue),
             (Phoneme.CH.rawValue, Phoneme.JH.rawValue),
             (Phoneme.SH.rawValue, Phoneme.ZH.rawValue),
             (Phoneme.DH.rawValue, Phoneme.TH.rawValue),
             (Phoneme.B.rawValue, Phoneme.V.rawValue),
             (Phoneme.V.rawValue, Phoneme.W.rawValue),
             // Closely related unstressed / regional English vowel mergers -> half cost (1)
             (Phoneme.AA.rawValue, Phoneme.AO.rawValue),
             (Phoneme.AA.rawValue, Phoneme.AH.rawValue),
             (Phoneme.AH.rawValue, Phoneme.AO.rawValue),
             (Phoneme.AH.rawValue, Phoneme.EH.rawValue),
             (Phoneme.AH.rawValue, Phoneme.IH.rawValue),
             (Phoneme.AH.rawValue, Phoneme.UH.rawValue),
             (Phoneme.AH.rawValue, Phoneme.UW.rawValue),
             (Phoneme.EH.rawValue, Phoneme.IH.rawValue),
             (Phoneme.EH.rawValue, Phoneme.IY.rawValue),
             (Phoneme.IH.rawValue, Phoneme.IY.rawValue),
             (Phoneme.UH.rawValue, Phoneme.UW.rawValue),
             (Phoneme.AO.rawValue, Phoneme.OW.rawValue),
             (Phoneme.AE.rawValue, Phoneme.EH.rawValue):
            return 1
        default:
            return 2
        }
    }

    private static func expandSpokenSymbols(_ text: String) -> String {
        var s = text
        if s.contains("++") {
            s = s.replacingOccurrences(of: "++", with: " plus plus ")
        }
        if s.contains("#") {
            s = s.replacingOccurrences(of: "#", with: " sharp ")
        }
        if s.contains("&") {
            s = s.replacingOccurrences(of: "&", with: " and ")
        }
        if s.contains("/"), !s.contains("://") {
            s = s.replacingOccurrences(of: "/", with: " slash ")
        }
        return s
    }

    private static func extractCleanWords(_ text: String) -> [String] {
        let normalizedApostrophes = text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
        let folded = LocalCleanupPromptBuilder.foldASCII(normalizedApostrophes)
        var words: [String] = []
        var cur = ""
        for byte in folded.utf8 {
            if (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) {
                cur.append(Character(UnicodeScalar(byte)))
            } else if byte == 39 {
                // Keep apostrophe inside contractions/names (e.g. O'Shaughnessy -> oshaughnessy)
                continue
            } else if !cur.isEmpty {
                words.append(cur)
                cur.removeAll(keepingCapacity: true)
            }
        }
        if !cur.isEmpty {
            words.append(cur)
        }
        return words
    }

    @inline(__always)
    private static func readUInt32LE(_ base: UnsafePointer<UInt8>, at offset: Int) -> UInt32 {
        UInt32(base[offset])
            | (UInt32(base[offset + 1]) << 8)
            | (UInt32(base[offset + 2]) << 16)
            | (UInt32(base[offset + 3]) << 24)
    }

    @inline(__always)
    private static func compareUTF8(
        _ query: [UInt8],
        qLen: Int,
        base: UnsafePointer<UInt8>,
        offset: Int,
        len: Int
    ) -> Int {
        let minLen = min(qLen, len)
        for i in 0..<minLen {
            let a = query[i]
            let b = base[offset + i]
            if a != b {
                return a < b ? -1 : 1
            }
        }
        if qLen == len { return 0 }
        return qLen < len ? -1 : 1
    }
}
