import Foundation

/// High-recall per-span contextual dictionary candidate retriever & conservative post-decode
/// spell-snap for Clear Dictation's `span_direct` v3 contract (byte-for-byte parity with
/// `retriever.py`).
///
/// Design invariant:
/// - Swift NEVER forces a dictionary replacement. It retrieves only dictionary entries that
///   plausibly match a concrete spoken span in the transcript (zero-match entries are omitted).
/// - The local LLM sees `"spoken" => Target | clue` and makes every contextual decision.
/// - `postDecodeSpellSnap` only corrects an actively edited OOV near-miss typo (e.g. `Webe` ->
///   `Wehbe` or glued `Shamirwehbe` -> `Shamir Wehbe`) and NEVER touches untouched raw words.
public enum LocalCleanupSpanRetriever {
    public struct Candidate: Equatable, Sendable {
        public let id: Int
        public let span: String
        public let spanStart: Int
        public let spanEnd: Int
        public let term: String
        public let clue: String
        public let score: Int
        public let reason: String

        public init(
            id: Int,
            span: String,
            spanStart: Int,
            spanEnd: Int,
            term: String,
            clue: String,
            score: Int,
            reason: String
        ) {
            self.id = id
            self.span = span
            self.spanStart = spanStart
            self.spanEnd = spanEnd
            self.term = term
            self.clue = clue
            self.score = score
            self.reason = reason
        }
    }

    private struct WordToken {
        let raw: String
        let folded: String
        let clean: String
        let cleanNum: String
        let start: Int
        let end: Int
    }

    private struct NgramSpan {
        let raw: String
        let start: Int
        let end: Int
        let clean: String
        let cleanNum: String
        let pk1: String
        let pk2: String
        let phonemes: [UInt8]
        let vowelKey: String
        let signature: LocalCleanupVocabularyIndex.SpanSignature

        init(raw: String, start: Int, end: Int, clean: String, cleanNum: String, useG2P: Bool) {
            self.raw = raw
            self.start = start
            self.end = end
            self.clean = clean
            self.cleanNum = cleanNum
            pk1 = LocalCleanupPromptBuilder.phoneticKey(raw)
            pk2 = secondaryPhoneticKey(raw)
            phonemes = useG2P ? LocalCleanupPhonetics.shared.phonemes(for: raw) : []
            vowelKey = vowelPhoneticKey(raw)
            let words = raw.split(whereSeparator: \.isWhitespace)
            let wordCount = max(1, words.count)
            signature = .init(
                wordCount: wordCount,
                isSpelledLetters: words.allSatisfy { $0.count == 1 && isASCIIAlpha(String($0)) },
                hasTechAbbreviationWord: wordCount == 2 && asciiWords(in: raw).contains {
                    ["control", "cuddle", "cuttle", "config", "library"].contains($0)
                },
                clean: .init(clean),
                cleanNumberHash: cleanNum.hashValue,
                pk1: .init(pk1),
                pk2: .init(pk2),
                vowelHash: vowelKey.hashValue,
                phonemes: .init(phonemes: phonemes)
            )
        }
    }

    private struct RawMatch {
        let start: Int
        let end: Int
        let span: String
        let term: String
        let clue: String
        let score: Int
        let reason: String
    }

    private static let spokenDigits: [String: String] = [
        "zero": "0",
        "oh": "0",
        "one": "1",
        "two": "2",
        "three": "3",
        "four": "4",
        "five": "5",
        "six": "6",
        "seven": "7",
        "eight": "8",
        "nine": "9",
        "zeros": "0s",
        "ones": "1s",
        "twos": "2s",
        "threes": "3s",
        "fours": "4s",
        "fives": "5s",
        "sixes": "6s",
        "sevens": "7s",
        "eights": "8s",
        "nines": "9s",
    ]

    private static let emailTLDs: [String] = [
        "agency", "ai", "app", "art", "au", "biz", "br", "ca", "ch", "cloud", "club", "co", "com",
        "de", "design", "dev", "digital", "edu", "email", "es", "eu", "fm", "fr", "gg", "gov",
        "group", "health", "in", "info", "io", "it", "jp", "law", "life", "live", "me", "media",
        "mx", "net", "news", "nl", "nyc", "nz", "org", "page", "press", "pro", "se", "sh", "shop",
        "site", "so", "social", "store", "studio", "team", "tech", "tv", "uk", "us", "vc", "work",
        "world", "xyz",
    ]

    private static let emailLeadStopwords: Set<String> = [
        "to", "from", "for", "at", "in", "on", "of", "the", "a", "an", "is", "are", "was", "be",
        "my", "your", "his", "her", "our", "their", "send", "email", "mail", "cc", "bcc",
        "forward", "reply", "write", "copy", "share", "add", "put", "drop", "message", "text",
        "contract", "receipt", "invoice", "quote", "deck", "report", "notes", "link", "invite",
        "confirmation", "itinerary", "agreement", "proposal", "lease", "documents", "files",
        "results", "draft", "address", "please", "hey", "hi", "um", "uh", "like", "just",
    ]

    private static let tldAlternation = emailTLDs.joined(separator: "|")

    private static let wordSpanRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9\u00C0-\u024F]+(?:['\u2019][A-Za-z0-9\u00C0-\u024F]+)*"#
    )
    private static let emailLocalTokenRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9\u00C0-\u024F'\u2019]+"#
    )
    private static let literalEmailRegex = try! NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#
    )
    private static let spokenEmailRegex = try! NSRegularExpression(
        pattern: #"\b([A-Za-z0-9\u00C0-\u024F'\u2019]+(?:\s+(?:dot|underscore|dash|hyphen|plus|[A-Za-z0-9\u00C0-\u024F'\u2019]+)){0,7}\s+at\s+[A-Za-z0-9\u00C0-\u024F]+(?:-[A-Za-z0-9\u00C0-\u024F]+)*(?:(?:\s+dot\s+|\.|\s+)[A-Za-z0-9\u00C0-\u024F]+(?:-[A-Za-z0-9\u00C0-\u024F]+)*){0,4}(?:\s+dot\s+|\.)(?:"# + tldAlternation + #")(?:(?:\s+dot\s+|\.)(?:uk|au|nz|jp|in|br|za|mx|il|sg|hk|kr|ca))?)\b"#,
        options: [.caseInsensitive]
    )
    private static let fusedDomainRegex = try! NSRegularExpression(
        pattern: #"\b[A-Za-z0-9\u00C0-\u024F._%+-]{4,}\.(?:"# + tldAlternation + #")\b"#,
        options: [.caseInsensitive]
    )
    private static let urlCueRegex = try! NSRegularExpression(
        pattern: #"(https?://|www\.|\bdot\s+(?:"# + tldAlternation + #")\b|\bslash\b|/[A-Za-z0-9])"#,
        options: [.caseInsensitive]
    )
    private static let emailCueRegex = try! NSRegularExpression(
        pattern: #"(@|\bat\s+[a-z0-9-]+(?:(?:\s+dot\s+|\.|\s+)[a-z0-9-]+){0,4}(?:\s+dot\s+|\.)(?:"# + tldAlternation + #")\b|\b[a-z0-9._%+-]{4,}\.(?:"# + tldAlternation + #")\b|\b(?:gmail|icloud|outlook|yahoo|fastmail|proton|protonmail|hotmail)\b|\bemail\b)"#,
        options: [.caseInsensitive]
    )
    private static let spokenURLRegex = try! NSRegularExpression(
        pattern: #"\b(?:https?\s+colon\s+slash\s+slash\s+)?[A-Za-z0-9]+(?:\s+(?:dot|dash|[A-Za-z0-9]+)){0,4}\s+dot\s+(?:"# + tldAlternation + #")(?:\s+slash\s+[A-Za-z0-9_-]+){0,3}\b"#,
        options: [.caseInsensitive]
    )
    private static let urlTermTLDRegex = try! NSRegularExpression(
        pattern: #"\.(?:"# + tldAlternation + #")\b"#,
        options: [.caseInsensitive]
    )
    private static let domainHostLabelRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.([A-Za-z]{2,16})$"#
    )
    private static let hintCueRegex = try! NSRegularExpression(
        pattern: #"(?:sounds\s+like|pronounced(?:\s+like|\s+as)?|heard\s+as|rhymes\s+with|spelled\s+like|aka)\s+(.+)"#,
        options: [.caseInsensitive]
    )
    private static let quotedHintRegex = try! NSRegularExpression(
        pattern: #"['\u2018\u2019"\u201C\u201D/]([A-Za-z0-9\u00C0-\u024F -]{2,28})['\u2018\u2019"\u201C\u201D/]"#
    )
    private static let parenQuotedRegex = try! NSRegularExpression(
        pattern: #"\([^)]*['\u2018\u2019"\u201C\u201D]([A-Za-z0-9\u00C0-\u024F -]{2,28})['\u2018\u2019"\u201C\u201D][^)]*\)"#
    )
    private static let leadArticleRegex = try! NSRegularExpression(
        pattern: #"^(?:the\s+word\s+|a\s+)"#,
        options: [.caseInsensitive]
    )
    private static let seaBeforeNRegex = try! NSRegularExpression(pattern: #"^sea(?=n)"#)
    private static let alAuAwBeforeSZRegex = try! NSRegularExpression(pattern: #"(?:al|au|aw)(?=[sz])"#)
    private static let eauxEndRegex = try! NSRegularExpression(pattern: #"eaux$"#)
    private static let tionEndRegex = try! NSRegularExpression(pattern: #"tion$"#)
    private static let sionEndRegex = try! NSRegularExpression(pattern: #"sion$"#)
    private static let finalYRegex = try! NSRegularExpression(pattern: #"(?:ey|ie|ee|y)$"#)
    private static let ouOwRegex = try! NSRegularExpression(pattern: #"(?:ou|ow)"#)
    private static let eaEndRegex = try! NSRegularExpression(pattern: #"ea$"#)
    private static let snapWordRegex = try! NSRegularExpression(pattern: #"\b[A-Za-z\u00C0-\u024F'\u2019]{3,}\b"#)
    private static let snapEmailRegex = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
    private static let snapURLRegex = try! NSRegularExpression(pattern: #"[A-Za-z0-9.-]+\.[A-Za-z]{2,}(?:/[A-Za-z0-9._~/-]*)?"#)
    private static let snapHandleRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9._%+-])@[A-Za-z0-9._-]{2,}"#)
    private static let spelledLettersRegex = try! NSRegularExpression(
        pattern: #"\b[a-z](?:\s+[a-z]){1,15}\b"#,
        options: [.caseInsensitive]
    )
    private static let unquotedHintStopwords: Set<String> = [
        "my", "our", "your", "his", "her", "their", "the", "a", "an", "is", "are", "was", "who",
        "which", "that", "works", "in", "on", "at", "from", "for", "with", "and", "but", "not",
    ]
    private static let composedEmailCueRegex = try! NSRegularExpression(
        pattern: #"\bat\s+[a-z0-9-]+(?:\s+[a-z0-9-]+){0,2}(?:\s+dot\s+|\.)[a-z]{2,16}\b"#,
        options: [.caseInsensitive]
    )
    private static let emailAlphaRunRegex = try! NSRegularExpression(pattern: #"[A-Za-z]+"#)

    // MARK: - Phonetic & Hint Primitives

    public static func cleanAlnum(_ text: String) -> String {
        let folded = LocalCleanupPromptBuilder.foldASCII(text)
        var out = ""
        out.reserveCapacity(folded.utf8.count)
        for byte in folded.utf8 {
            if (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) {
                out.append(Character(UnicodeScalar(byte)))
            }
        }
        return out
    }

    public static func vowelPhoneticKey(_ word: String) -> String {
        var s = cleanAlnum(word)
        guard !s.isEmpty else { return "" }
        s = s.replacingOccurrences(of: "ph", with: "f")
            .replacingOccurrences(of: "gh", with: "")
            .replacingOccurrences(of: "ck", with: "k")
            .replacingOccurrences(of: "ch", with: "x")
            .replacingOccurrences(of: "sh", with: "x")
            .replacingOccurrences(of: "th", with: "t")
        s = s.replacingOccurrences(of: "c", with: "k")
            .replacingOccurrences(of: "q", with: "k")
            .replacingOccurrences(of: "z", with: "s")
            .replacingOccurrences(of: "v", with: "b")
            .replacingOccurrences(of: "y", with: "i")
            .replacingOccurrences(of: "w", with: "u")
        if s.count > 1 {
            let first = s[s.startIndex]
            let rest = s[s.index(after: s.startIndex)...].replacingOccurrences(of: "h", with: "")
            s = String(first) + rest
        }
        s = replaceRegex(eaEndRegex, in: s, with: "ia")
        s = s.replacingOccurrences(of: "ea", with: "i")
            .replacingOccurrences(of: "ee", with: "i")
            .replacingOccurrences(of: "ie", with: "i")
            .replacingOccurrences(of: "ei", with: "i")
            .replacingOccurrences(of: "ey", with: "i")
        s = s.replacingOccurrences(of: "oe", with: "o")
            .replacingOccurrences(of: "oa", with: "o")
            .replacingOccurrences(of: "ou", with: "o")
        return collapseConsecutive(s)
    }

    public static func secondaryPhoneticKey(_ word: String) -> String {
        var s = cleanAlnum(word)
        guard !s.isEmpty else { return "" }
        // Expand literal 'x' -> 'ks' BEFORE encoding palatal 'sh'/'ch'/'tion'/'sea(n)' as 'x'.
        s = s.replacingOccurrences(of: "x", with: "ks")
        s = replaceRegex(seaBeforeNRegex, in: s, with: "xo")
        s = s.replacingOccurrences(of: "sio", with: "xo")
        s = replaceRegex(alAuAwBeforeSZRegex, in: s, with: "o")
        s = s.replacingOccurrences(of: "aw", with: "o")
        s = replaceRegex(eauxEndRegex, in: s, with: "o")
        s = s.replacingOccurrences(of: "eau", with: "o")
        s = s.replacingOccurrences(of: "ough", with: "o")
        s = s.replacingOccurrences(of: "augh", with: "o")
        s = replaceRegex(tionEndRegex, in: s, with: "xn")
        s = replaceRegex(sionEndRegex, in: s, with: "xn")
        s = replaceRegex(finalYRegex, in: s, with: "i")
        s = replaceRegex(ouOwRegex, in: s, with: "o")
        s = s.replacingOccurrences(of: "wh", with: "w")
            .replacingOccurrences(of: "wr", with: "r")
            .replacingOccurrences(of: "kn", with: "n")
            .replacingOccurrences(of: "gn", with: "n")
        s = s.replacingOccurrences(of: "ph", with: "f")
            .replacingOccurrences(of: "gh", with: "")
            .replacingOccurrences(of: "ck", with: "k")
            .replacingOccurrences(of: "sch", with: "x")
        s = s.replacingOccurrences(of: "ch", with: "x")
            .replacingOccurrences(of: "sh", with: "x")
            .replacingOccurrences(of: "th", with: "t")
            .replacingOccurrences(of: "qu", with: "k")
        s = s.replacingOccurrences(of: "sz", with: "x")
            .replacingOccurrences(of: "cz", with: "x")
            .replacingOccurrences(of: "zh", with: "j")
        s = s.replacingOccurrences(of: "c", with: "k")
            .replacingOccurrences(of: "q", with: "k")
            .replacingOccurrences(of: "z", with: "s")
            .replacingOccurrences(of: "v", with: "b")
            .replacingOccurrences(of: "w", with: "u")
        if s.count > 1 {
            let first = s[s.startIndex]
            let rest = s[s.index(after: s.startIndex)...].replacingOccurrences(of: "h", with: "")
            s = String(first) + rest
        }
        s = collapseConsecutive(s)
        if s.count <= 2 {
            return s
        }
        let first = s[s.startIndex]
        var rest = ""
        rest.reserveCapacity(s.count)
        for ch in s.dropFirst() {
            if ch != "a" && ch != "e" && ch != "i" && ch != "o" && ch != "u" {
                rest.append(ch)
            }
        }
        return rest.isEmpty ? String(s.prefix(2)) : (String(first) + rest)
    }

    public static func extractPronunciationHints(from clue: String) -> [String] {
        guard !clue.isEmpty else { return [] }
        var hints: [String] = []
        var seen = Set<String>()

        func addHint(_ raw: String) {
            let h = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let hc = cleanAlnum(h)
            if hc.count >= 2 && seen.insert(hc).inserted {
                hints.append(h)
            }
        }

        let nsClue = clue as NSString
        let fullRange = NSRange(location: 0, length: nsClue.length)
        if let m = hintCueRegex.firstMatch(in: clue, range: fullRange), m.numberOfRanges > 1 {
            let tailRange = m.range(at: 1)
            if tailRange.location != NSNotFound {
                let tail = nsClue.substring(with: tailRange)
                let nsTail = tail as NSString
                let quotedMatches = quotedHintRegex.matches(
                    in: tail,
                    range: NSRange(location: 0, length: nsTail.length)
                )
                if !quotedMatches.isEmpty {
                    for qm in quotedMatches where qm.numberOfRanges > 1 {
                        let r = qm.range(at: 1)
                        if r.location != NSNotFound {
                            addHint(nsTail.substring(with: r))
                        }
                    }
                } else {
                    let clause = tail.split(
                        maxSplits: 1,
                        omittingEmptySubsequences: false,
                        whereSeparator: { ";).!?".contains($0) }
                    ).first.map(String.init) ?? ""
                    let commaPieces = clause.split(separator: ",")
                    for (pieceIdx, rawPiece) in commaPieces.enumerated() {
                        var piece = String(rawPiece).trimmingCharacters(in: .whitespacesAndNewlines)
                        piece = replaceRegex(leadArticleRegex, in: piece, with: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let pieceWords = piece.split(whereSeparator: \.isWhitespace)
                        if pieceIdx == 0 {
                            if pieceWords.count >= 1 && pieceWords.count <= 3 {
                                addHint(piece)
                            }
                        } else {
                            let lowerWords = pieceWords.map { $0.lowercased() }
                            if pieceWords.count >= 1 && pieceWords.count <= 2
                                && !lowerWords.contains(where: { unquotedHintStopwords.contains($0) }) {
                                addHint(piece)
                            } else {
                                break
                            }
                        }
                    }
                }
            }
        }

        for pm in parenQuotedRegex.matches(in: clue, range: fullRange) where pm.numberOfRanges > 1 {
            let r = pm.range(at: 1)
            if r.location != NSNotFound {
                addHint(nsClue.substring(with: r))
            }
        }

        return hints
    }

    // MARK: - Per-Span Retrieval

    /// Analyzes `config`'s active dictionary ahead of time (e.g. while the person is still speaking),
    /// so the first cleanup with a large dictionary doesn't pay for it.
    public static func prepare(for config: DictationConfig) {
        _ = LocalCleanupVocabularyIndex.terms(for: config.effectiveVocabulary, useG2P: true)
    }

    /// Frees analyzed dictionary terms under memory pressure. They are rebuilt on next use.
    public static func releasePreparedVocabulary() {
        LocalCleanupVocabularyIndex.releaseCache()
    }

    /// Retrieves grounded per-span dictionary candidates in transcript appearance order.
    /// Zero-match dictionary entries are NEVER returned.
    public static func retrieveCandidates(
        vocabulary: [String: String],
        transcript: String,
        maxPerSpan: Int = 3,
        maxTotal: Int = 12,
        useG2P: Bool = true
    ) -> [Candidate] {
        guard !vocabulary.isEmpty,
              !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              maxTotal > 0 else {
            return []
        }

        let nsTranscript = transcript as NSString
        let fullRange = NSRange(location: 0, length: nsTranscript.length)
        let foldedTr = LocalCleanupPromptBuilder.foldASCII(transcript)
        let tokens = tokenizeWords(transcript)
        let ngramSpans = buildNgramSpans(transcript: transcript, tokens: tokens, maxN: useG2P ? 4 : 3, useG2P: useG2P)

        // Pre-extract literal and spoken email spans.
        var emailSpans: [(span: String, start: Int, end: Int)] = []
        for m in literalEmailRegex.matches(in: transcript, range: fullRange) {
            var r = m.range
            if useG2P, let swiftRange = Range(r, in: transcript) {
                var tokStart = swiftRange.lowerBound
                while tokStart > transcript.startIndex {
                    let prev = transcript.index(before: tokStart)
                    if transcript[prev].isWhitespace { break }
                    tokStart = prev
                }
                var tokEnd = swiftRange.upperBound
                while tokEnd < transcript.endIndex && !transcript[tokEnd].isWhitespace {
                    tokEnd = transcript.index(after: tokEnd)
                }
                let token = transcript[tokStart..<tokEnd]
                // Reject Mastodon/ActivityPub federated handles (`@user@host.tld`), URL userinfo,
                // or matches glued after a non-ASCII letter (`césar@host.tld`).
                if token.hasPrefix("@") || token.contains("://") || token.contains("/") {
                    continue
                }
                if swiftRange.lowerBound > transcript.startIndex {
                    let prevChar = transcript[transcript.index(before: swiftRange.lowerBound)]
                    if prevChar.isLetter || prevChar.isNumber {
                        continue
                    }
                    // Recover ASR doubled-local-part stutters (`user@user@gmail.com`) by expanding
                    // the span to cover the full whitespace token when it does not start with `@`.
                    if prevChar == "@" {
                        let expanded = NSRange(tokStart..<swiftRange.upperBound, in: transcript)
                        if expanded.location != NSNotFound {
                            r = expanded
                        }
                    }
                }
            }
            emailSpans.append((nsTranscript.substring(with: r), r.location, r.location + r.length))
        }
        for m in spokenEmailRegex.matches(in: transcript, range: fullRange) where m.numberOfRanges > 1 {
            let r = m.range(at: 1)
            guard r.location != NSNotFound else { continue }
            var s = r.location
            let e = r.location + r.length
            var rawSp = nsTranscript.substring(with: r)
            // Trim leading prose stopwords before " at " using case-insensitive search directly
            // on `rawSp` so UTF-16 length-expanding characters (e.g. `İ` -> `i\u{0307}`) never skew indices.
            let nsRawSp = rawSp as NSString
            let atRange = nsRawSp.range(of: " at ", options: [.backwards, .caseInsensitive])
            if atRange.location != NSNotFound && atRange.location > 0 {
                let leftPart = nsRawSp.substring(to: atRange.location)
                let nsLeft = leftPart as NSString
                let leftMatches = emailLocalTokenRegex.matches(
                    in: leftPart,
                    range: NSRange(location: 0, length: nsLeft.length)
                )
                var trimStart = 0
                // In G2P mode, if an explicit recipient preposition/verb ("to", "cc", "bcc", "email")
                // precedes the local-part inside a longer prose prefix (e.g. "redlines to nakahara at ..."),
                // advance past the last recipient cue so preceding object nouns don't pollute the local-part.
                if useG2P && leftMatches.count >= 2 {
                    let recipientCues: Set<String> = ["to", "cc", "bcc", "email", "mail"]
                    for idx in stride(from: leftMatches.count - 2, through: 0, by: -1) {
                        let w = nsLeft.substring(with: leftMatches[idx].range).lowercased()
                        if recipientCues.contains(w) {
                            trimStart = idx + 1
                            break
                        }
                    }
                }
                while leftMatches.count - trimStart > 1 {
                    let word = nsLeft.substring(with: leftMatches[trimStart].range).lowercased()
                    if emailLeadStopwords.contains(word) {
                        trimStart += 1
                    } else {
                        break
                    }
                }
                if trimStart > 0 {
                    let delta = leftMatches[trimStart].range.location
                    s += delta
                    rawSp = nsTranscript.substring(with: NSRange(location: s, length: e - s))
                }
            }
            if !emailSpans.contains(where: { !(e <= $0.start || s >= $0.end) }) {
                emailSpans.append((rawSp, s, e))
            }
        }
        for m in fusedDomainRegex.matches(in: transcript, range: fullRange) {
            let r = m.range
            let s = r.location
            let e = r.location + r.length
            if !emailSpans.contains(where: { !(e <= $0.start || s >= $0.end) }) {
                emailSpans.append((nsTranscript.substring(with: r), s, e))
            }
        }

        var urlSpans: [(span: String, start: Int, end: Int)] = []
        for m in spokenURLRegex.matches(in: transcript, range: fullRange) {
            let r = m.range
            urlSpans.append((nsTranscript.substring(with: r), r.location, r.location + r.length))
        }

        let analyzed = LocalCleanupVocabularyIndex.terms(for: vocabulary, useG2P: useG2P)

        // Group email entries by local-part for exact-domain sibling pruning.
        var emailsByLocal: [String: [String]] = [:]
        for term in vocabulary.keys where term.contains("@") {
            let parts = LocalCleanupPromptBuilder.foldASCII(term).split(separator: "@", maxSplits: 1)
            if let local = parts.first {
                let loc = cleanAlnum(String(local))
                if !loc.isEmpty {
                    emailsByLocal[loc, default: []].append(term)
                }
            }
        }

        // Pre-compute single-word non-email dictionary entries (clean lowercase) so email scoring
        // can avoid letting a 1-vowel sibling email (e.g. `mila.grant@redmill.org`) hijack an exact
        // spoken sibling name (`Milo`).
        var exactSingleWordVocab: Set<String> = []
        if useG2P {
            for term in vocabulary.keys where !term.contains("@") && !term.contains(" ") && !term.contains(".") {
                let c = analyzed[term]?.clean ?? cleanAlnum(term)
                if c.count >= 3 && isASCIIAlpha(c) {
                    exactSingleWordVocab.insert(c)
                }
            }
        }

        var rawMatches: [RawMatch] = []
        for (term, clue) in vocabulary {
            guard let features = analyzed[term] else { continue }
            if term.contains("@") {
                if let match = scoreEmailEntry(
                    term: term,
                    clue: clue,
                    transcript: transcript,
                    foldedTr: foldedTr,
                    emailSpans: emailSpans,
                    emailsByLocal: emailsByLocal,
                    exactSingleWordVocab: exactSingleWordVocab,
                    useG2P: useG2P
                ) {
                    rawMatches.append(match)
                }
            } else if features.isURL {
                let termTLD = useG2P ? domainTLD(of: term) : nil
                let hasLiteralOrSpokenURL = hasRegexMatch(urlCueRegex, in: foldedTr)
                    || (termTLD.map { hasDomainCue(forTLD: $0, in: foldedTr) } ?? false)
                guard hasLiteralOrSpokenURL else { continue }
                let tClean = cleanAlnum(stripURLSchemeAndWWW(term))
                var matched = false
                if let termTLD,
                   let domMatch = scoreDomainEntry(
                       term: term,
                       clue: clue,
                       tld: termTLD,
                       transcript: transcript,
                       useG2P: useG2P
                   ) {
                    rawMatches.append(domMatch)
                    matched = true
                }
                if !matched {
                    for (sp, s, e) in urlSpans {
                        let normalized = sp
                            .replacingOccurrences(of: " dot ", with: "", options: .caseInsensitive)
                            .replacingOccurrences(of: " slash ", with: "", options: .caseInsensitive)
                            .replacingOccurrences(of: " dash ", with: "", options: .caseInsensitive)
                        let spClean = cleanAlnum(normalized)
                        if spClean == tClean || LocalCleanupPromptBuilder.levenshtein(tClean, spClean, maxDistance: 3) <= 3 {
                            rawMatches.append(RawMatch(
                                start: s, end: e, span: sp, term: term, clue: clue, score: 95, reason: "url_span"
                            ))
                            matched = true
                            break
                        }
                    }
                }
                if !matched {
                    rawMatches.append(contentsOf: scoreNormalEntry(term: term, clue: clue, features: features, ngramSpans: ngramSpans, useG2P: useG2P))
                }
            } else {
                rawMatches.append(contentsOf: scoreNormalEntry(term: term, clue: clue, features: features, ngramSpans: ngramSpans, useG2P: useG2P))
            }
        }

        // Synthesize grounded local-part candidates for unsaved glued email local-parts composed
        // from dictionary names (e.g. "astridwebby at iCloud.com" -> "astridwebby" => astridwehbe)
        // when no saved `@` email matched the span.
        rawMatches.append(contentsOf: synthesizeGluedEmailLocalPartMatches(
            vocabulary: vocabulary,
            analyzed: analyzed,
            transcript: transcript,
            emailSpans: emailSpans,
            existingMatches: rawMatches,
            useG2P: useG2P
        ))

        guard !rawMatches.isEmpty else { return [] }

        // When the spoken words already are a saved term, only an alternative with a clue gives the
        // model a reason to change them. Bare look-alikes would just invite a wrong swap.
        let exactSpans = Set(rawMatches.lazy.filter { $0.reason == "exact" }.map { $0.start..<$0.end })
        if useG2P, !exactSpans.isEmpty {
            rawMatches.removeAll { item in
                item.reason != "exact" && !item.reason.hasPrefix("hint")
                    && item.clue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && exactSpans.contains(item.start..<item.end)
            }
        }

        // Sort deterministically: (spanStart, -score, term.lowercased(), term)
        rawMatches.sort { a, b in
            if a.start != b.start { return a.start < b.start }
            if a.score != b.score { return a.score > b.score }
            let al = a.term.lowercased()
            let bl = b.term.lowercased()
            if al != bl { return al < bl }
            return a.term < b.term
        }

        // Deduplicate same (term, overlapping_span) keeping highest score.
        var byTermDedup: [RawMatch] = []
        var keptRangesByTerm: [String: [Range<Int>]] = [:]
        for item in rawMatches {
            let range = item.start..<item.end
            if keptRangesByTerm[item.term, default: []].contains(where: { $0.overlaps(range) }) {
                continue
            }
            keptRangesByTerm[item.term, default: []].append(range)
            byTermDedup.append(item)
        }

        // Far more matches than can fit: skip clustering, which would chain neighbors together.
        if useG2P, byTermDedup.count > maxTotal * 8 {
            return makeCandidates(selectCrowdedMatches(byTermDedup, transcript: transcript, analyzed: analyzed, maxPerSpan: maxPerSpan, maxTotal: maxTotal))
        }

        // Group overlapping matches into span clusters in transcript order.
        let orderedForClusters = byTermDedup.sorted { a, b in
            if a.start != b.start { return a.start < b.start }
            if a.end != b.end { return a.end < b.end }
            if a.score != b.score { return a.score > b.score }
            return a.term.lowercased() < b.term.lowercased()
        }
        var clusters: [[RawMatch]] = []
        for item in orderedForClusters {
            var placed = false
            for idx in clusters.indices {
                let clStart = clusters[idx].map(\.start).min() ?? item.start
                let clEnd = clusters[idx].map(\.end).max() ?? item.end
                if !(item.end <= clStart || item.start >= clEnd) {
                    clusters[idx].append(item)
                    placed = true
                    break
                }
            }
            if !placed {
                clusters.append([item])
            }
        }

        var selected: [RawMatch] = []
        var overflowed = false
        for var cl in clusters {
            cl.sort { a, b in
                if a.score != b.score { return a.score > b.score }
                let al = a.term.lowercased()
                let bl = b.term.lowercased()
                if al != bl { return al < bl }
                return a.term < b.term
            }
            let hasStrongEmail = cl.contains(where: { $0.reason == "email_span" && $0.score >= 110 })
            let hasStrongURL = useG2P && cl.contains(where: { $0.reason == "url_span" && $0.score >= 110 })
            let exactFullMatches = useG2P ? cl.filter { $0.reason == "exact" && $0.score == 100 } : []
            let topScore = cl[0].score
            let topReason = cl[0].reason
            var kept: [RawMatch] = []
            var keptCountBySpan: [String: Int] = [:]
            let clusterSafetyLimit = useG2P ? max(maxPerSpan * 2, 6) : maxPerSpan
            for (position, item) in cl.enumerated() {
                if hasStrongEmail {
                    if item.reason != "email_span" { continue }
                } else if hasStrongURL {
                    if item.reason != "url_span" { continue }
                }
                // Drop non-exact partial sub-span noise inside an exact multi-word/hyphenated match
                // (e.g. 'Jean' -> John/Jon inside 'Jean-Luc' -> Jean-Luc exact:100).
                if useG2P && item.reason != "exact" && exactFullMatches.contains(where: { exact in
                    exact.start <= item.start
                        && item.end <= exact.end
                        && (exact.end - exact.start) > (item.end - item.start)
                }) {
                    continue
                }
                // Preserve strong first-sound-matching phonetic_d1 spelling siblings competing
                // against an exact or g2p_exact sibling on the same span (e.g. Alisha/Alicia,
                // Zackary/Zachary, Nikolas/Nicholas, Freyja/Freya, Kowalski/Kovalski, Bret/Brex).
                let isExactSiblingPhoneticD1 = (topReason == "exact" || (useG2P && topReason == "g2p_exact"))
                    && item.reason == "phonetic_d1" && item.score >= 68
                let isWeakFuzzy = (item.reason == "phonetic_d1" && !isExactSiblingPhoneticD1)
                    || item.reason == "phonetic_d2"
                    || item.reason == "char_d2"
                    || item.reason == "hint_fuzzy"
                if item.score < topScore - 35
                    && (item.reason == "phonetic_d1" || item.reason == "phonetic_d2" || item.reason == "char_d2") {
                    continue
                }
                if useG2P && topScore >= 85 && isWeakFuzzy && item.score <= topScore - 18 {
                    continue
                }
                if useG2P {
                    let spanKey = "\(item.start):\(item.end)"
                    let spanLimit = item.score >= 85 ? max(maxPerSpan, 5) : maxPerSpan
                    if (keptCountBySpan[spanKey] ?? 0) >= spanLimit {
                        overflowed = true
                        continue
                    }
                    kept.append(item)
                    keptCountBySpan[spanKey, default: 0] += 1
                    if kept.count >= clusterSafetyLimit {
                        if position < cl.count - 1 { overflowed = true }
                        break
                    }
                } else {
                    kept.append(item)
                    if kept.count >= maxPerSpan {
                        break
                    }
                }
            }
            selected.append(contentsOf: kept)
        }

        // Deduplicate repeated (span.lowercased(), term) across multiple occurrences in one utterance.
        var finalItems: [RawMatch] = []
        var seenPairs = Set<String>()
        for item in selected {
            let key = "\(item.span.lowercased())\u{001F}\(item.term)"
            if seenPairs.insert(key).inserted {
                finalItems.append(item)
            }
        }

        if useG2P, overflowed || finalItems.count > maxTotal {
            return makeCandidates(selectCrowdedMatches(byTermDedup, transcript: transcript, analyzed: analyzed, maxPerSpan: maxPerSpan, maxTotal: maxTotal))
        }

        // Enforce global cap maxTotal while preserving transcript appearance order.
        if finalItems.count > maxTotal {
            let rankedIndices = finalItems.indices.sorted { i, j in
                if finalItems[i].score != finalItems[j].score {
                    return finalItems[i].score > finalItems[j].score
                }
                return i < j
            }
            let keepSet = Set(rankedIndices.prefix(maxTotal))
            finalItems = finalItems.enumerated().compactMap { keepSet.contains($0.offset) ? $0.element : nil }
        }

        return makeCandidates(finalItems)
    }

    /// Chooses matches when a dictionary produces more than fit (large dictionaries, long dictations).
    ///
    /// Judges each match against the words it covers rather than against its neighbors, so one busy
    /// phrase can't hide another. The order combines the match score with how close the sounds and
    /// letters really are and signs that the spoken words were a name or term: capitalized
    /// mid-sentence, or not in the English lexicon. Look-alikes of ordinary words get few slots, and
    /// already-correct spellings come last.
    private static func selectCrowdedMatches(
        _ matches: [RawMatch],
        transcript: String,
        analyzed: [String: LocalCleanupVocabularyIndex.Term],
        maxPerSpan: Int,
        maxTotal: Int
    ) -> [RawMatch] {
        struct Ranked {
            let match: RawMatch
            var quality: Int
            var isOrdinary = false
        }
        let phonetics = LocalCleanupPhonetics.shared
        let nsTranscript = transcript as NSString
        // Where each sentence's first word begins, and whether it is capitalized.
        var sentences: [(start: Int, isCapitalized: Bool)] = []
        var awaitsStart = true
        var location = 0
        for character in transcript {
            if awaitsStart, character.isLetter || character.isNumber {
                sentences.append((location, !character.isLowercase))
                awaitsStart = false
            } else if ".!?:".contains(character) {
                awaitsStart = true
            }
            location += character.utf16.count
        }
        func startsSentence(_ location: Int) -> Bool { sentences.contains { $0.start == location } }
        /// Whether every word in `range` reads as plain English rather than part of a name.
        ///
        /// Speech models capitalize names, so a lowercase English word is rarely one. That says nothing
        /// in a sentence that isn't capitalized at all.
        func isOrdinaryText(_ range: Range<Int>) -> Bool {
            let text = nsTranscript.substring(with: NSRange(location: range.lowerBound, length: range.count))
            let words = asciiWords(in: text)
            if words.allSatisfy(LocalCleanupVocabularyIndex.commonWords.contains) { return true }
            guard sentences.last(where: { $0.start <= range.lowerBound })?.isCapitalized == true,
                  words.allSatisfy({ phonetics.lookupWord($0) != nil }) else { return false }
            let start = text.firstIndex { !$0.isWhitespace } ?? text.startIndex
            guard text[start].isUppercase else { return !text.contains(where: \.isUppercase) }
            let offset = text.utf16.distance(from: text.startIndex, to: start)
            return startsSentence(range.lowerBound + offset) && !text[text.index(after: start)...].contains(where: \.isUppercase)
        }
        typealias Traits = (phonemes: [UInt8], clean: String, wordCount: Int, bonus: Int, isEveryday: Bool, isOrdinary: Bool)
        var spanTraits: [Int: [Int: Traits]] = [:]

        func traits(of item: RawMatch) -> Traits {
            if let known = spanTraits[item.start]?[item.end] { return known }
            let words = asciiWords(in: item.span)
            var bonus = 0
            if item.span.first?.isUppercase == true, !startsSentence(item.start) { bonus += 15 }
            if words.contains(where: { $0.count >= 3 && phonetics.lookupWord($0) == nil }) { bonus += 10 }
            let isEveryday = words.allSatisfy(LocalCleanupVocabularyIndex.commonWords.contains)
            let result = (
                phonemes: phonetics.phonemes(for: item.span),
                clean: cleanAlnum(item.span),
                wordCount: wordCount(in: item.span),
                bonus: bonus,
                isEveryday: isEveryday,
                isOrdinary: !item.span.contains(where: \.isUppercase) && isOrdinaryText(item.start..<item.end)
            )
            spanTraits[item.start, default: [:]][item.end] = result
            return result
        }

        // "Tell Ray" ~ "Teri" loses to "Ray" ~ "Rae": the extra word is plain English, and the name alone
        // matches at least as well. Names split by the speech model ("Lon Hin" ~ "Lonhyn") are untouched.
        func swallowsOrdinaryWord(_ item: RawMatch) -> Bool {
            guard !item.reason.hasPrefix("hint"), let term = analyzed[item.term],
                  traits(of: item).wordCount > term.wordCount else { return false }
            return matches.contains { other in
                other.start >= item.start && other.end <= item.end
                    && (other.end - other.start) < (item.end - item.start)
                    && other.score >= item.score && !traits(of: other).isOrdinary
                    && isOrdinaryText(item.start..<other.start) && isOrdinaryText(other.end..<item.end)
            }
        }

        /// Share of letters that differ, from 0 (same spelling) to 1. A "sounds like" hint counts as a spelling.
        func spellingDistance(_ item: RawMatch) -> Double {
            let span = traits(of: item).clean
            let term = analyzed[item.term]
            return ([term?.clean ?? cleanAlnum(item.term)] + (term?.hints.map(\.clean) ?? [])).map { spelling in
                let longest = max(span.count, spelling.count, 1)
                let edits = LocalCleanupPromptBuilder.levenshtein(span, spelling, maxDistance: longest)
                return Double(min(edits, longest)) / Double(longest)
            }.min() ?? 1
        }
        /// Share of sounds that differ, from 0 (same sound) to 1, trusting a "sounds like" hint over the spelling.
        func soundDistance(_ item: RawMatch) -> Double {
            let span = traits(of: item).phonemes
            let term = analyzed[item.term]
            return ([term?.phonemes ?? []] + (term?.hints.map(\.phonemes) ?? [])).map { sounds in
                let limit = max(span.count, sounds.count, 1) * 2
                return Double(min(LocalCleanupPhonetics.scaledPhonemeDistance(sounds, span, maxScaledDistance: limit), limit)) / Double(limit)
            }.min() ?? 1
        }

        var survivors: [Ranked] = []
        for item in matches {
            var localTop = item
            var isCovered = false
            for other in matches where other.start < item.end && item.start < other.end {
                let isStrongAddress = other.score >= 110 && (other.reason == "email_span" || other.reason == "url_span")
                let isWiderExact = other.reason == "exact" && other.score == 100 && item.reason != "exact"
                    && other.start <= item.start && item.end <= other.end
                    && (other.end - other.start) > (item.end - item.start)
                if (isStrongAddress && item.reason != other.reason) || isWiderExact {
                    isCovered = true
                    break
                }
                if other.score > localTop.score { localTop = other }
            }
            if isCovered { continue }
            let isSpellingSibling = item.reason == "phonetic_d1" && item.score >= 68
                && (localTop.reason == "exact" || localTop.reason == "g2p_exact")
            let isWeak = ["phonetic_d1", "phonetic_d2", "char_d2", "hint_fuzzy"].contains(item.reason)
            let itemTraits = traits(of: item)
            // Drop weak matches beside a strong one, unless the letters say the weak one is just as close.
            if isWeak, !isSpellingSibling, localTop.score >= 85, item.score <= localTop.score - 18,
               itemTraits.isOrdinary || spellingDistance(item) >= spellingDistance(localTop) { continue }
            if swallowsOrdinaryWord(item) { continue }

            // An explicit "sounds like" hint is the person's own instruction, so it is never demoted.
            // Neither is a saved term said out loud in another form ("one password" ~ "1Password").
            let isSameText = item.span.lowercased() == item.term.lowercased()
            let isExplicit = item.reason.hasPrefix("hint") || (item.reason == "exact" && !isSameText) || item.reason == "email_span" || item.reason == "url_span"
            var quality = item.score + itemTraits.bonus
            if !isExplicit {
                let soundGap = soundDistance(item)
                // Pronunciations of unusual names are guesses, so either signal alone can vouch for a match.
                // When neither does, chance found the term, and offering it only invites a wrong swap.
                let letterGap = spellingDistance(item)
                if item.reason != "exact", min(soundGap, letterGap) > 0.5 { continue }
                quality -= Int(70 * min(soundGap, letterGap) + 30 * max(soundGap, letterGap))
                if itemTraits.isEveryday { quality -= 60 } else if itemTraits.isOrdinary { quality -= 40 }
            }
            if isSameText { quality -= 60 }
            survivors.append(Ranked(
                match: item, quality: quality, isOrdinary: itemTraits.isOrdinary && !isExplicit && item.reason != "exact"
            ))
        }

        func isBetter(_ a: Ranked, _ b: Ranked) -> Bool {
            if a.quality != b.quality { return a.quality > b.quality }
            if a.match.score != b.match.score { return a.match.score > b.match.score }
            if a.match.start != b.match.start { return a.match.start < b.match.start }
            return a.match.term < b.match.term
        }

        // Repeated words share one slot, because prompts already list every occurrence of a span.
        var ranked: [Ranked] = []
        var countBySpan: [String: Int] = [:]
        var seenPairs = Set<String>()
        for var item in survivors.sorted(by: isBetter) {
            let spanKey = item.match.span.lowercased()
            guard seenPairs.insert("\(spanKey)\u{001F}\(item.match.term)").inserted else { continue }
            let rank = countBySpan[spanKey, default: 0]
            guard rank < maxPerSpan else { continue }
            countBySpan[spanKey] = rank + 1
            item.quality -= 8 * rank
            ranked.append(item)
        }
        ranked.sort(by: isBetter)
        // Never offer an alternative spelling without also offering the exact match it competes with.
        let exactBySpan = Dictionary(
            survivors.lazy.filter { $0.match.reason == "exact" }.map { ($0.match.span.lowercased(), $0.match) },
            uniquingKeysWith: { first, _ in first }
        )
        var picked: [RawMatch] = []
        var pickedExactSpans = Set<String>()
        // One look-alike of an ordinary word among 30 saved terms is a clue. Among thousands, chance alone
        // produces several per sentence, so they get fewer slots as the dictionary grows.
        var ordinaryRoom = max(maxTotal / 4, min(maxTotal, maxTotal * 300 / max(analyzed.count, 1)))
        for item in ranked {
            if item.isOrdinary {
                guard ordinaryRoom > 0 else { continue }
                ordinaryRoom -= 1
            }
            let spanKey = item.match.span.lowercased()
            let exact = exactBySpan[spanKey]
            if item.match.reason == "exact", pickedExactSpans.contains(spanKey) { continue }
            let needsExact = exact != nil && !pickedExactSpans.contains(spanKey)
            let isExact = item.match.reason == "exact"
            guard picked.count + (needsExact && !isExact ? 2 : 1) <= maxTotal else { continue }
            if needsExact, let exact {
                picked.append(exact)
                pickedExactSpans.insert(spanKey)
            }
            if !isExact { picked.append(item.match) }
        }
        // Models lean toward the first option listed, so offer the closest one first.
        let order = Dictionary(
            survivors.map { ("\($0.match.start):\($0.match.term)", $0.match.reason == "exact" ? 1_000 : $0.quality) },
            uniquingKeysWith: max
        )
        return picked.sorted { a, b in
            if a.start != b.start { return a.start < b.start }
            let (first, second) = (order["\(a.start):\(a.term)"] ?? 0, order["\(b.start):\(b.term)"] ?? 0)
            if first != second { return first > second }
            return a.term < b.term
        }
    }

    /// Every scored pair for `transcript`, with or without the index, so tests can prove they agree.
    static func scoredPairs(
        _ analyzed: [String: LocalCleanupVocabularyIndex.Term],
        transcript: String,
        usingIndex: Bool
    ) -> [String] {
        let spans = buildNgramSpans(transcript: transcript, tokens: tokenizeWords(transcript), maxN: 4, useG2P: true)
        return analyzed.flatMap { term, features in
            scoreNormalEntry(
                term: term, clue: features.clue, features: features, ngramSpans: spans, useG2P: true, usingIndex: usingIndex
            ).map { "\(term)|\($0.start)-\($0.end)|\($0.score)|\($0.reason)" }
        }.sorted()
    }

    private static func makeCandidates(_ matches: [RawMatch]) -> [Candidate] {
        matches.enumerated().map { offset, item in
            Candidate(
                id: offset + 1,
                span: item.span,
                spanStart: item.start,
                spanEnd: item.end,
                term: item.term,
                clue: item.clue,
                score: item.score,
                reason: item.reason
            )
        }
    }

    private static let cursorProperNounStopwords: Set<String> = [
        "I", "We", "You", "He", "She", "They", "It", "The", "This", "That", "These", "Those",
        "Please", "Check", "Thanks", "Thank", "Hello", "Hey", "Hi", "Let's", "Just", "Also",
        "After", "Before", "Because", "When", "Where", "What", "Which", "While", "Monday",
        "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday", "January",
        "February", "March", "April", "May", "June", "July", "August", "September", "October",
        "November", "December", "Ya", "Hola", "Oye", "Pero", "Para", "Con", "Por", "Dr", "Mr", "Ms", "Mrs",
    ]

    private static let cursorProperNounRegex = try! NSRegularExpression(
        pattern: #"\b[A-Z][A-Za-z0-9'\-]{2,}\b"#
    )
    private static let cursorTranscriptWordRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z][A-Za-z'\-]*"#
    )

    private static func extractCursorTerms(from cursorContext: CursorContext?) -> [String: String] {
        guard let cursorContext else { return [:] }
        var terms: [String: String] = [:]
        let clue = "name/term already written in surrounding text — inherit exact spelling"
        for source in [cursorContext.beforeCursor, cursorContext.afterCursor] where !source.isEmpty {
            let ns = source as NSString
            let matches = cursorProperNounRegex.matches(
                in: source,
                range: NSRange(location: 0, length: ns.length)
            )
            for (idx, match) in matches.enumerated() {
                let raw = ns.substring(with: match.range)
                let clean = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
                guard clean.count >= 3, !cursorProperNounStopwords.contains(clean) else { continue }
                let isCamel = clean.dropFirst().contains(where: \.isUppercase)
                if isCamel || idx > 0 || clean.count >= 4 {
                    terms[clean] = clue
                }
            }
        }
        return terms
    }

    private static func foldCursorPhonetic(_ text: String) -> String {
        var folded = String(text.lowercased().filter { $0.isASCII && $0.isLetter })
        let replacements: [(String, String)] = [
            ("ph", "f"), ("bh", "v"), ("mh", "v"), ("gh", ""),
            ("kh", "k"), ("sh", "s"), ("ch", "k"), ("ck", "k"),
            ("x", "h"), ("j", "h"), ("z", "s"), ("q", "k"), ("c", "k"), ("y", "i"),
        ]
        for (src, dst) in replacements {
            folded = folded.replacingOccurrences(of: src, with: dst)
        }
        var collapsed = ""
        collapsed.reserveCapacity(folded.count)
        var last: Character?
        for ch in folded where ch != last {
            collapsed.append(ch)
            last = ch
        }
        return collapsed
    }

    /// Retrieves dictionary phonetic candidates AND extracts likely proper nouns / CamelCase terms
    /// from `cursorContext`, adding a lightweight cross-language phonetic fallback (e.g. Spanish J/X,
    /// Irish bh/mh, split CamelCase compounds) for cursor terms that English Metaphone misses.
    public static func retrieveCandidatesWithCursorContext(
        vocabulary: [String: String],
        transcript: String,
        cursorContext: CursorContext?,
        maxTotal: Int = 12
    ) -> [Candidate] {
        let cursorTerms = extractCursorTerms(from: cursorContext)
        guard !vocabulary.isEmpty || !cursorTerms.isEmpty else { return [] }

        var mergedVocab = vocabulary
        for (term, clue) in cursorTerms where mergedVocab[term] == nil {
            mergedVocab[term] = clue
        }

        var results = retrieveCandidates(
            vocabulary: mergedVocab,
            transcript: transcript,
            maxTotal: maxTotal
        )
        guard !cursorTerms.isEmpty, results.count < maxTotal else { return results }

        let existingTermsLower = Set(results.map { $0.term.lowercased() })
        let nsTr = transcript as NSString
        let wordMatches = cursorTranscriptWordRegex.matches(
            in: transcript,
            range: NSRange(location: 0, length: nsTr.length)
        )
        struct TrSpan {
            let text: String
            let start: Int
            let end: Int
        }
        var spans: [TrSpan] = wordMatches.map { m in
            TrSpan(text: nsTr.substring(with: m.range), start: m.range.location, end: m.range.location + m.range.length)
        }
        if wordMatches.count >= 2 {
            for i in 0..<(wordMatches.count - 1) {
                let a = wordMatches[i]
                let b = wordMatches[i + 1]
                let gap = nsTr.substring(with: NSRange(location: a.range.location + a.range.length, length: b.range.location - (a.range.location + a.range.length)))
                if gap.trimmingCharacters(in: .whitespaces).isEmpty {
                    let combined = "\(nsTr.substring(with: a.range)) \(nsTr.substring(with: b.range))"
                    spans.append(TrSpan(text: combined, start: a.range.location, end: b.range.location + b.range.length))
                }
            }
        }

        let sortedCursorTerms = cursorTerms.keys.sorted()
        for term in sortedCursorTerms {
            guard results.count < maxTotal else { break }
            guard !existingTermsLower.contains(term.lowercased()) else { continue }
            let tl = String(term.lowercased().filter { $0.isASCII && $0.isLetter })
            guard tl.count >= 3 else { continue }
            let tp = foldCursorPhonetic(term)
            let maxLenDiff = max(3, tl.count / 2)

            var bestSpan: TrSpan?
            var bestScore = 99.0
            for sp in spans {
                let sl = String(sp.text.lowercased().filter { $0.isASCII && $0.isLetter })
                guard sl.count >= 3, abs(sl.count - tl.count) <= maxLenDiff else { continue }
                let maxRawLen = max(sl.count, tl.count)
                let rawMaxDist = Int(ceil(0.38 * Double(maxRawLen)))
                let dRaw = Double(LocalCleanupPromptBuilder.levenshtein(sl, tl, maxDistance: rawMaxDist + 1)) / Double(maxRawLen)

                let spP = foldCursorPhonetic(sp.text)
                let maxPhLen = max(1, max(spP.count, tp.count))
                let phMaxDist = Int(ceil(0.38 * Double(maxPhLen)))
                let dPh = Double(LocalCleanupPromptBuilder.levenshtein(spP, tp, maxDistance: phMaxDist + 1)) / Double(maxPhLen)

                let score = min(dRaw, dPh)
                if score <= 0.38 && score < bestScore {
                    bestScore = score
                    bestSpan = sp
                }
            }

            if let bestSpan, let clue = mergedVocab[term] ?? cursorTerms[term] {
                results.append(
                    Candidate(
                        id: results.count + 1,
                        span: bestSpan.text,
                        spanStart: bestSpan.start,
                        spanEnd: bestSpan.end,
                        term: term,
                        clue: clue,
                        score: 100 - Int(bestScore * 100),
                        reason: "cursor_phonetic_fallback"
                    )
                )
            }
        }
        return results
    }

    /// Formats Contract A (`span_direct`) grounded dictionary block (`"spoken" => Target | clue`).
    public static func formatGroundedDictDirect(_ candidates: [Candidate]) -> String {
        var lines: [String] = []
        lines.reserveCapacity(candidates.count)
        for c in candidates {
            let sp = LocalCleanupPromptBuilder.escapeDelimiterTags(c.span)
            let term = LocalCleanupPromptBuilder.escapeDelimiterTags(c.term)
            let clue = LocalCleanupPromptBuilder.escapeDelimiterTags(c.clue)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clue.isEmpty {
                lines.append("\"\(sp)\" => \(term) | \(clue)")
            } else {
                lines.append("\"\(sp)\" => \(term)")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Conservative Post-Decode Spell-Snap

    /// Conservative post-decode spell-snap for `span_direct` mode.
    ///
    /// Corrects only actively edited OOV near-miss typos (e.g. `Webby` -> `Webe` snapped to
    /// `Wehbe`, `kind` -> `Kaih` snapped to `Khai`, glued `Shamirwehbe` -> `Shamir Wehbe`, or a
    /// same-domain 1–2 edit email typo). NEVER touches untouched words from the raw transcript.
    public static func postDecodeSpellSnap(
        output: String,
        rawTranscript: String,
        candidates: [Candidate]
    ) -> String {
        guard !candidates.isEmpty, !output.isEmpty else { return output }

        var rawWordsLower = Set<String>()
        let nsRaw = rawTranscript as NSString
        for m in emailLocalTokenRegex.matches(in: rawTranscript, range: NSRange(location: 0, length: nsRaw.length)) {
            let w = nsRaw.substring(with: m.range).lowercased()
            rawWordsLower.insert(w)
        }
        let candTermsExact = Set(candidates.map(\.term))
        let candTermsLowerSet = Set(candidates.map { $0.term.lowercased() })
        let nonEmailCandTermsLower = Set(
            candidates.map(\.term)
                .filter { !$0.contains("@") && !$0.contains("/") && !$0.contains(" ") }
                .map { cleanAlnum($0) }
                .filter { $0.count >= 3 }
        )
        let rawLower = rawTranscript.lowercased()
        var out = output

        // 1. Glued FirstLast split guard (e.g. "Shamirwehbe" -> "Shamir Wehbe").
        // Guard against email/URL delimiters (`@`, `.`, `/`, `_`, `%`, `+`, `-`) and never split
        // a token that is itself an explicit dictionary candidate (e.g. `WordPress` when both
        // `Word` and `Press` are also in `<dict>`).
        let nameTerms = candidates.map(\.term).filter {
            !$0.contains("@") && !$0.contains("/") && !$0.contains(" ") && $0.count >= 3
        }
        for a in nameTerms {
            for b in nameTerms where a != b {
                let glued = (a + b).lowercased()
                guard !rawWordsLower.contains(glued), !candTermsLowerSet.contains(glued) else { continue }
                let escaped = NSRegularExpression.escapedPattern(for: a + b)
                let pattern = #"(?<![@/A-Za-z0-9_%+-])(?<![A-Za-z0-9]\.)"# + escaped + #"(?![@/A-Za-z0-9_%+-])(?!\.[A-Za-z0-9])"#
                if let pat = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                    let nsOut = out as NSString
                    let protected = protectedEmailAndURLRanges(in: out)
                    let matches = pat.matches(in: out, range: NSRange(location: 0, length: nsOut.length))
                    if !matches.isEmpty {
                        let mutable = NSMutableString(string: out)
                        for m in matches.reversed() {
                            guard !rangeOverlapsAny(m.range, protected) else { continue }
                            mutable.replaceCharacters(in: m.range, with: "\(a) \(b)")
                        }
                        out = mutable as String
                    }
                }
            }
        }

        // 2a. Email / URL near-miss snap (only if the model actually emitted an email/URL token).
        for c in candidates {
            let term = c.term
            if term.contains(" ") || term.count < 3 { continue }
            guard term.contains("@") || Self.isURLTerm(term, useG2P: true) else { continue }
            if out.contains(term) { continue }
            let isEmail = term.contains("@")
            let regex = isEmail ? snapEmailRegex : snapURLRegex
            let tLow = term.lowercased()
            let tDomain = isEmail ? tLow.split(separator: "@", maxSplits: 1).last.map(String.init) : nil
            let nsOut = out as NSString
            for m in regex.matches(in: out, range: NSRange(location: 0, length: nsOut.length)) {
                if isEmail && !isStandaloneEmailMatch(m.range, in: out) {
                    continue
                }
                let w = nsOut.substring(with: m.range)
                let wLow = w.lowercased()
                if candTermsLowerSet.contains(wLow)
                    || rawWordsLower.contains(wLow)
                    || rawTranscript.localizedCaseInsensitiveContains(w) {
                    continue
                }
                if isEmail {
                    if wLow.contains("-") && !tLow.contains("-") && (rawLower.contains("dash") || rawLower.contains("hyphen")) {
                        continue
                    }
                    if wLow.contains("_") && !tLow.contains("_") && rawLower.contains("underscore") {
                        continue
                    }
                    if wLow.contains("+") && !tLow.contains("+") && rawLower.contains("plus") {
                        continue
                    }
                    if let wLoc = wLow.split(separator: "@", maxSplits: 1).first.map(String.init),
                       let tLoc = tLow.split(separator: "@", maxSplits: 1).first.map(String.init) {
                        let wParts = splitAlnumTokens(wLoc)
                        let tParts = splitAlnumTokens(tLoc)
                        let conflictsExactOtherName = zip(wParts, tParts).contains { wp, tp in
                            wp != tp && nonEmailCandTermsLower.contains(wp)
                        }
                        if conflictsExactOtherName { continue }
                    }
                }
                if LocalCleanupPromptBuilder.levenshtein(wLow, tLow, maxDistance: 2) <= 2 {
                    if let tDomain {
                        let wDomain = wLow.split(separator: "@", maxSplits: 1).last.map(String.init)
                        if wDomain != tDomain { continue }
                    }
                    out = nsOut.replacingCharacters(in: m.range, with: term)
                    break
                }
            }
        }

        // 2b. Single-word near-miss silent-letter / transposition snap for actively edited words.
        // Evaluate all unique single-word candidates per output token so:
        // - Lowercase/cased matches of ANY retrieved candidate (e.g. `darien` alongside `Darian` in
        //   `very_casual` mode) are NEVER overwritten by a phonetically similar competing candidate.
        // - Ambiguous near-misses that match multiple competing candidates are left untouched.
        struct WordSnapSpec {
            let term: String
            let tClean: String
            let tPK1: String
            let tPK2: String
            let tSorted: [Character]
            let tFirstLower: String?
        }
        var seenWordSpecs = Set<String>()
        var wordSpecs: [WordSnapSpec] = []
        for c in candidates {
            let term = c.term
            guard !term.contains(" "),
                  term.count >= 3,
                  !term.contains("@"),
                  !Self.isURLTerm(term, useG2P: true) else { continue }
            let key = term.lowercased()
            guard seenWordSpecs.insert(key).inserted else { continue }
            let tClean = cleanAlnum(term)
            guard tClean.count >= 3 else { continue }
            wordSpecs.append(
                WordSnapSpec(
                    term: term,
                    tClean: tClean,
                    tPK1: LocalCleanupPromptBuilder.phoneticKey(term),
                    tPK2: secondaryPhoneticKey(term),
                    tSorted: tClean.sorted(),
                    tFirstLower: term.first?.lowercased()
                )
            )
        }

        if !wordSpecs.isEmpty {
            let nsOut = out as NSString
            let protected = protectedEmailAndURLRanges(in: out)
            let wordMatches = snapWordRegex.matches(in: out, range: NSRange(location: 0, length: nsOut.length))
            var replacements: [(range: NSRange, value: String)] = []
            for m in wordMatches {
                guard !rangeOverlapsAny(m.range, protected) else { continue }
                let w = nsOut.substring(with: m.range)
                let wLower = w.lowercased()
                if candTermsLowerSet.contains(wLower) || rawWordsLower.contains(wLower) {
                    continue
                }
                let hasPossessive = w.count >= 5 && (w.hasSuffix("'s") || w.hasSuffix("\u{2019}s"))
                let strippedPossessiveBase = hasPossessive ? String(w.dropLast(2)) : w
                let strippedBaseLower = strippedPossessiveBase.lowercased()
                if hasPossessive,
                   candTermsLowerSet.contains(strippedBaseLower) || rawWordsLower.contains(strippedBaseLower) {
                    continue
                }

                var matchedTarget: String?
                var isAmbiguous = false
                for spec in wordSpecs {
                    let possessiveSuffix: String
                    let wBase: String
                    if hasPossessive && !spec.term.hasSuffix("'s") && !spec.term.hasSuffix("\u{2019}s") {
                        possessiveSuffix = String(w.suffix(2))
                        wBase = strippedPossessiveBase
                    } else {
                        possessiveSuffix = ""
                        wBase = w
                    }
                    let wClean = cleanAlnum(wBase)
                    if wClean.count < 3 || abs(wClean.count - spec.tClean.count) > 2 {
                        continue
                    }
                    let cDist = LocalCleanupPromptBuilder.levenshtein(wClean, spec.tClean, maxDistance: 2)
                    guard cDist >= 1 else { continue }
                    let sameAnagram = (wClean.count == spec.tClean.count && wClean.sorted() == spec.tSorted && cDist <= 2)
                    let samePhonetic = (!spec.tPK1.isEmpty && LocalCleanupPromptBuilder.phoneticKey(wBase) == spec.tPK1)
                        || (!spec.tPK2.isEmpty && secondaryPhoneticKey(wBase) == spec.tPK2)
                    let droppedInitialDigraphH: Bool = {
                        guard cDist == 1, spec.tClean.count >= 4, wClean.count == spec.tClean.count - 1 else { return false }
                        for prefix in ["sh", "ch", "th", "wh", "kh"] {
                            if spec.tClean.hasPrefix(prefix) {
                                let withoutH = String(prefix.prefix(1)) + String(spec.tClean.dropFirst(2))
                                if wClean == withoutH { return true }
                            }
                        }
                        return false
                    }()
                    if (cDist == 1 && samePhonetic) || (sameAnagram && wBase.first?.lowercased() == spec.tFirstLower) || droppedInitialDigraphH {
                        let candidateValue = spec.term + possessiveSuffix
                        if let existing = matchedTarget, existing != candidateValue {
                            isAmbiguous = true
                            break
                        }
                        matchedTarget = candidateValue
                    }
                }
                if !isAmbiguous, let target = matchedTarget {
                    replacements.append((m.range, target))
                }
            }
            if !replacements.isEmpty {
                let mutable = NSMutableString(string: out)
                for rep in replacements.reversed() {
                    mutable.replaceCharacters(in: rep.range, with: rep.value)
                }
                out = mutable as String
            }
        }

        // 3. Composed-email local-part near-miss snap for unsaved emails built from dictionary names
        // (e.g. "Astrid Webby at iCloud dot com" -> "astridwebe@icloud.com" -> "astridwehbe@icloud.com").
        out = snapComposedEmailLocalParts(
            in: out,
            rawTranscript: rawTranscript,
            candidates: candidates,
            rawWordsLower: rawWordsLower,
            candTermsExact: candTermsExact
        )

        return out
    }

    private struct EmailNameSnapCandidate {
        let tClean: String
        let tPK1: String
        let tPK2: String
        let tSorted: [Character]
        let tFirstLower: Character?
        let spanRanges: [(start: Int, end: Int)]
        let adjacentAnchors: [String]
    }

    private static let emailSyntaxStopwords: Set<String> = [
        "dot", "com", "net", "org", "edu", "gov", "io", "ai", "co", "me", "app", "dev", "law",
        "tech", "xyz", "health", "gmail", "icloud", "outlook", "yahoo", "fastmail", "proton",
        "protonmail", "hotmail", "slash", "dash", "hyphen", "underscore", "and", "or", "with",
        "but", "that", "this", "then", "into", "onto", "over", "under", "about", "after",
        "before", "email", "mail",
    ]

    /// Snaps silent-letter / transposition near-misses of retrieved dictionary names inside
    /// newly composed email local-parts (e.g. `astridwebe@icloud.com` -> `astridwehbe@icloud.com`,
    /// `astrid.webe@icloud.com` -> `astrid.wehbe@icloud.com`, `mikewebe@company.com` ->
    /// `mikewehbe@company.com`) while never modifying saved emails, untouched transcript words,
    /// non-ASCII local-parts, URLs/handles, ambiguous competing spellings, or domains.
    private static func snapComposedEmailLocalParts(
        in output: String,
        rawTranscript: String,
        candidates: [Candidate],
        rawWordsLower: Set<String>,
        candTermsExact: Set<String>
    ) -> String {
        guard output.contains("@") else { return output }
        let foldedRaw = LocalCleanupPromptBuilder.foldASCII(rawTranscript)
        let rawHasEmailCue = hasRegexMatch(emailCueRegex, in: foldedRaw)
            || hasRegexMatch(composedEmailCueRegex, in: foldedRaw)
        guard rawHasEmailCue else { return output }

        // Build an ASCII-folded untouched-word set from `foldedRaw` containing both collapsed
        // alphanumeric tokens (`María` -> `maria`, `O'Neil` -> `oneil`) and pure ASCII letter runs
        // (`marc2026` -> `marc`, `webe23` -> `webe`) so verbatim words are never rewritten.
        var untouchedRawAlpha = Set<String>()
        for w in rawWordsLower {
            let folded = LocalCleanupPromptBuilder.foldASCII(w)
            let cleaned = cleanAlnum(folded)
            if !cleaned.isEmpty {
                untouchedRawAlpha.insert(cleaned)
            }
        }
        let nsFoldedRaw = foldedRaw as NSString
        let fullFoldedRange = NSRange(location: 0, length: nsFoldedRaw.length)
        for m in emailLocalTokenRegex.matches(in: foldedRaw, range: fullFoldedRange) {
            let cleaned = cleanAlnum(nsFoldedRaw.substring(with: m.range))
            if !cleaned.isEmpty {
                untouchedRawAlpha.insert(cleaned)
            }
        }
        for m in emailAlphaRunRegex.matches(in: foldedRaw, range: fullFoldedRange) {
            let run = nsFoldedRaw.substring(with: m.range).lowercased()
            if !run.isEmpty {
                untouchedRawAlpha.insert(run)
            }
        }
        // Protect explicitly spelled-out letter sequences (e.g. "M I L E S" -> "miles",
        // "A B E L" -> "abel") so they are treated as verbatim user spelling.
        for m in spelledLettersRegex.matches(in: foldedRaw, range: fullFoldedRange) {
            let joined = cleanAlnum(nsFoldedRaw.substring(with: m.range))
            if joined.count >= 2 {
                untouchedRawAlpha.insert(joined)
            }
        }

        // Collect eligible alphabetic name candidates (excluding emails, URLs/domains, multi-word
        // terms, symbol acronyms, and short <4-letter names), grouping multiple spans per term.
        // Also remember each candidate's single-word spoken span text (`spanCleans`) because
        // `retrieveCandidates` deduplicates repeated `(span, term)` occurrences in one utterance
        // (e.g. "Astrid Webby ... or Mike Webby ...").
        var spansByTerm: [String: (term: String, spans: [(start: Int, end: Int)], spanCleans: Set<String>)] = [:]
        var termOrder: [String] = []
        for c in candidates {
            let term = c.term
            guard !term.contains("@"),
                  !term.contains("/"),
                  !term.contains("."),
                  !term.contains(" "),
                  !term.contains("#"),
                  !term.contains("&"),
                  !term.contains("("),
                  !term.contains(")"),
                  !Self.isURLTerm(term, useG2P: true) else { continue }
            let tClean = cleanAlnum(term)
            guard tClean.count >= 4, isASCIIAlpha(tClean) else { continue }
            let spanClean = c.span.contains(" ") ? "" : cleanAlnum(c.span)
            if spansByTerm[tClean] == nil {
                var cleans = Set<String>()
                if !spanClean.isEmpty { cleans.insert(spanClean) }
                spansByTerm[tClean] = (term, [(c.spanStart, c.spanEnd)], cleans)
                termOrder.append(tClean)
            } else {
                spansByTerm[tClean]?.spans.append((c.spanStart, c.spanEnd))
                if !spanClean.isEmpty { spansByTerm[tClean]?.spanCleans.insert(spanClean) }
            }
        }
        guard !termOrder.isEmpty else { return output }

        // Tokenize rawTranscript once to derive strictly candidate-scoped adjacent anchors
        // (words immediately next to a candidate's spoken span without crossing clause/sentence
        // punctuation, and never function/email-syntax stopwords).
        let nsRaw = rawTranscript as NSString
        let rawTokMatches = wordSpanRegex.matches(
            in: rawTranscript,
            range: NSRange(location: 0, length: nsRaw.length)
        )
        struct RawTok {
            let start: Int
            let end: Int
            let raw: String
            let clean: String
        }
        let rawToks: [RawTok] = rawTokMatches.map { m in
            let raw = nsRaw.substring(with: m.range)
            return RawTok(
                start: m.range.location,
                end: m.range.location + m.range.length,
                raw: raw,
                clean: cleanAlnum(raw)
            )
        }

        func isCleanAdjacencyGap(between left: RawTok, and right: RawTok) -> Bool {
            guard right.start >= left.end else { return false }
            let gap = nsRaw.substring(with: NSRange(location: left.end, length: right.start - left.end))
            // Disallow clause/sentence punctuation between adjacent name parts.
            if gap.contains(where: { ",;:?!\n\r".contains($0) }) {
                return false
            }
            if gap.contains(".") {
                // Allow a period only immediately after a single-letter initial (e.g. "J. Webby").
                return left.clean.count == 1 && gap.trimmingCharacters(in: .whitespaces) == "."
            }
            return true
        }

        // Also map overlapping clean candidate terms for adjacent tokens (e.g. "Connor" -> "conor").
        var cleanCandTermByTokenIdx: [Int: [String]] = [:]
        for c in candidates {
            let term = c.term
            guard !term.contains("@"),
                  !term.contains("/"),
                  !term.contains("."),
                  !term.contains(" "),
                  !term.contains("#"),
                  !term.contains("&"),
                  !term.contains("("),
                  !term.contains(")"),
                  !Self.isURLTerm(term, useG2P: true) else { continue }
            let tc = cleanAlnum(term)
            guard tc.count >= 2, isASCIIAlpha(tc) else { continue }
            let spanClean = c.span.contains(" ") ? "" : cleanAlnum(c.span)
            for idx in rawToks.indices {
                let tok = rawToks[idx]
                if !(tok.end <= c.spanStart || tok.start >= c.spanEnd)
                    || (!spanClean.isEmpty && tok.clean == spanClean) {
                    cleanCandTermByTokenIdx[idx, default: []].append(tc)
                }
            }
        }

        let nameCands: [EmailNameSnapCandidate] = termOrder.compactMap { tClean in
            guard let entry = spansByTerm[tClean] else { return nil }
            var anchorSet = Set<String>()
            for idx in rawToks.indices {
                let tok = rawToks[idx]
                let overlapsCand = entry.spans.contains { !(tok.end <= $0.start || tok.start >= $0.end) }
                    || entry.spanCleans.contains(tok.clean)
                guard overlapsCand else { continue }
                for adjIdx in [idx - 1, idx + 1] where rawToks.indices.contains(adjIdx) {
                    let adj = rawToks[adjIdx]
                    // Skip tokens that are part of the same candidate span.
                    if entry.spans.contains(where: { !(adj.end <= $0.start || adj.start >= $0.end) })
                        || entry.spanCleans.contains(adj.clean) {
                        continue
                    }
                    let left = adjIdx < idx ? adj : tok
                    let right = adjIdx < idx ? tok : adj
                    guard isCleanAdjacencyGap(between: left, and: right) else { continue }

                    let adjClean = adj.clean
                    if adjClean.count == 1 && isASCIIAlpha(adjClean) {
                        // For 1-letter pronouns/articles ("a", "i"), require an explicit initial
                        // period ("A. Webby", "I. Webby") to avoid prose words leaking as anchors.
                        let gap = nsRaw.substring(with: NSRange(location: left.end, length: right.start - left.end))
                        let hasInitialDot = adjIdx < idx && gap.trimmingCharacters(in: .whitespaces) == "."
                        if (adjClean != "a" && adjClean != "i") || hasInitialDot {
                            anchorSet.insert(adjClean)
                        }
                    } else if adjClean.count >= 2
                        && isASCIIAlpha(adjClean)
                        && !emailLeadStopwords.contains(adjClean)
                        && !emailSyntaxStopwords.contains(adjClean) {
                        anchorSet.insert(adjClean)
                    }
                    // If the adjacent token itself resolved to a clean dictionary name (e.g.
                    // "Connor" -> "Conor"), allow its dictionary spelling as an anchor too.
                    for mapped in cleanCandTermByTokenIdx[adjIdx] ?? [] where mapped != tClean {
                        anchorSet.insert(mapped)
                    }
                }
            }
            let sortedAnchors = anchorSet.sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs < rhs
            }
            return EmailNameSnapCandidate(
                tClean: tClean,
                tPK1: LocalCleanupPromptBuilder.phoneticKey(entry.term),
                tPK2: secondaryPhoneticKey(entry.term),
                tSorted: tClean.sorted(),
                tFirstLower: tClean.first,
                spanRanges: entry.spans,
                adjacentAnchors: sortedAnchors
            )
        }
        guard !nameCands.isEmpty else { return output }

        let candTermsLowerExact = Set(candTermsExact.map { $0.lowercased() })
        let rawLower = rawTranscript.lowercased()

        func isNearMiss(_ segLow: String, of cand: EmailNameSnapCandidate) -> Bool {
            guard segLow != cand.tClean,
                  !untouchedRawAlpha.contains(segLow),
                  segLow.count >= 3,
                  abs(segLow.count - cand.tClean.count) <= 2,
                  isASCIIAlpha(segLow) else {
                return false
            }
            let cDist = LocalCleanupPromptBuilder.levenshtein(segLow, cand.tClean, maxDistance: 2)
            let sameAnagram = (segLow.count == cand.tClean.count && segLow.sorted() == cand.tSorted && cDist <= 2)
            let samePhonetic = (!cand.tPK1.isEmpty && LocalCleanupPromptBuilder.phoneticKey(segLow) == cand.tPK1)
                || (!cand.tPK2.isEmpty && secondaryPhoneticKey(segLow) == cand.tPK2)
            return (cDist == 1 && samePhonetic) || (sameAnagram && segLow.first == cand.tFirstLower)
        }

        func matchCase(_ lowerReplacement: String, like original: String) -> String {
            if original == original.lowercased() {
                return lowerReplacement
            }
            if original == original.uppercased() {
                return lowerReplacement.uppercased()
            }
            if let first = original.first, first.isUppercase,
               original.dropFirst() == original.dropFirst().lowercased() {
                return lowerReplacement.prefix(1).uppercased() + lowerReplacement.dropFirst()
            }
            return lowerReplacement
        }

        func snapAlphaRun(_ run: String, exactRunsLower: Set<String>) -> String {
            let runLow = run.lowercased()
            // Never alter a run that already matches a retrieved candidate or verbatim transcript word.
            if nameCands.contains(where: { $0.tClean == runLow }) || untouchedRawAlpha.contains(runLow) {
                return run
            }

            // Case A: whole alphabetic run is a near-miss. Count across ALL candidates first so
            // competing spellings (e.g. Sara vs Sarah) never get filtered into false uniqueness.
            let directMatches = nameCands.filter { isNearMiss(runLow, of: $0) }
            if directMatches.count > 1 {
                return run
            }
            if let target = directMatches.first {
                guard !exactRunsLower.contains(target.tClean) else { return run }
                return matchCase(target.tClean, like: run)
            }

            // Case B: glued `anchor + nearMiss` or `nearMiss + anchor` using ONLY anchors
            // adjacent to each candidate's spoken span in rawTranscript.
            // First bail if the run already contains an exact `anchor + candidate` composition.
            for cand in nameCands {
                for anchor in cand.adjacentAnchors {
                    if runLow == anchor + cand.tClean || runLow == cand.tClean + anchor {
                        return run
                    }
                }
            }

            var proposed = Set<String>()
            var sawAmbiguity = false
            for cand in nameCands {
                for anchor in cand.adjacentAnchors {
                    if runLow.hasPrefix(anchor) {
                        let remLow = String(runLow.dropFirst(anchor.count))
                        if remLow.count >= 3, isNearMiss(remLow, of: cand) {
                            // Check if any OTHER candidate is also an exact/near-miss for `remLow`.
                            let competing = nameCands.contains { other in
                                other.tClean != cand.tClean && (other.tClean == remLow || isNearMiss(remLow, of: other))
                            }
                            if competing {
                                sawAmbiguity = true
                            } else if !exactRunsLower.contains(cand.tClean) {
                                let prefixOrig = String(run.prefix(anchor.count))
                                let suffixOrig = String(run.dropFirst(anchor.count))
                                proposed.insert(prefixOrig + matchCase(cand.tClean, like: suffixOrig))
                            }
                        }
                    }
                    if runLow.hasSuffix(anchor) {
                        let remLow = String(runLow.dropLast(anchor.count))
                        if remLow.count >= 3, isNearMiss(remLow, of: cand) {
                            let competing = nameCands.contains { other in
                                other.tClean != cand.tClean && (other.tClean == remLow || isNearMiss(remLow, of: other))
                            }
                            if competing {
                                sawAmbiguity = true
                            } else if !exactRunsLower.contains(cand.tClean) {
                                let prefixOrig = String(run.dropLast(anchor.count))
                                let suffixOrig = String(run.suffix(anchor.count))
                                proposed.insert(matchCase(cand.tClean, like: prefixOrig) + suffixOrig)
                            }
                        }
                    }
                }
            }

            guard !sawAmbiguity, proposed.count == 1, let winner = proposed.first else {
                return run
            }
            return winner
        }

        let nsOut = output as NSString
        let emailMatches = snapEmailRegex.matches(
            in: output,
            range: NSRange(location: 0, length: nsOut.length)
        )
        guard !emailMatches.isEmpty else { return output }

        let mutable = NSMutableString(string: output)
        var changed = false
        for m in emailMatches.reversed() {
            guard isStandaloneEmailMatch(m.range, in: output) else { continue }
            let email = nsOut.substring(with: m.range)
            let emailLow = email.lowercased()
            if candTermsLowerExact.contains(emailLow) || rawLower.contains(emailLow) {
                continue
            }
            guard let atIdx = email.firstIndex(of: "@") else { continue }
            let local = String(email[..<atIdx])
            let domain = String(email[atIdx...])

            // Never rewrite `+tag` sub-address labels (e.g. `travel+miles@willow.net`): only inspect
            // alphabetic runs in the base mailbox prefix before `+`.
            let baseLocal: String
            let plusSuffix: String
            if let plusIdx = local.firstIndex(of: "+") {
                baseLocal = String(local[..<plusIdx])
                plusSuffix = String(local[plusIdx...])
            } else {
                baseLocal = local
                plusSuffix = ""
            }

            let nsLocal = baseLocal as NSString
            let runMatches = emailAlphaRunRegex.matches(
                in: baseLocal,
                range: NSRange(location: 0, length: nsLocal.length)
            )
            guard !runMatches.isEmpty else { continue }
            let exactRunsLower = Set(runMatches.map { nsLocal.substring(with: $0.range).lowercased() })
            let mutableLocal = NSMutableString(string: baseLocal)
            var localChanged = false
            for rm in runMatches.reversed() {
                let run = nsLocal.substring(with: rm.range)
                let snapped = snapAlphaRun(run, exactRunsLower: exactRunsLower)
                if snapped != run {
                    mutableLocal.replaceCharacters(in: rm.range, with: snapped)
                    localChanged = true
                }
            }
            if localChanged {
                mutable.replaceCharacters(in: m.range, with: (mutableLocal as String) + plusSuffix + domain)
                changed = true
            }
        }
        return changed ? (mutable as String) : output
    }

    private static func isStandaloneEmailMatch(_ range: NSRange, in text: String) -> Bool {
        guard let swiftRange = Range(range, in: text) else { return false }
        // Reject matches glued to a preceding Unicode letter (e.g. `césar@company.com`),
        // `@` (e.g. `@cass@glasshouse.social`), `/` or `:` (URL userinfo).
        if swiftRange.lowerBound > text.startIndex {
            let prevChar = text[text.index(before: swiftRange.lowerBound)]
            if prevChar.isLetter || prevChar.isNumber || "@/:_%+-".contains(prevChar) {
                return false
            }
        }
        // Reject URLs containing `://` or a path `/...` in the same whitespace token.
        var tokStart = swiftRange.lowerBound
        while tokStart > text.startIndex {
            let before = text.index(before: tokStart)
            if text[before].isWhitespace { break }
            tokStart = before
        }
        var tokEnd = swiftRange.upperBound
        while tokEnd < text.endIndex && !text[tokEnd].isWhitespace {
            tokEnd = text.index(after: tokEnd)
        }
        let token = text[tokStart..<tokEnd]
        if token.contains("://") || token.contains("/") {
            return false
        }
        return true
    }

    private static func isASCIIAlpha(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy {
            ($0.value >= 97 && $0.value <= 122) || ($0.value >= 65 && $0.value <= 90)
        }
    }

    // MARK: - Dictionary Pronunciation Rule Parsing & Formatting

    /// Outcome of normalizing a single spoken word captured via the Dictionary pronunciation mic.
    public enum PronunciationCaptureOutcome: Equatable, Sendable {
        case empty
        case alreadyExact(String)
        case captured(String)
    }

    private static let trailingSoundsLikeBlockRegex = try! NSRegularExpression(
        pattern: #"\s*\(\s*sounds\s+like\s+([^)]*)\)\s*$"#,
        options: [.caseInsensitive]
    )

    /// Splits a dictionary rule string (e.g. `"my dog's name (sounds like ‘also’, ‘oh so’)"`)
    /// into its clean semantic context and its explicit pronunciation aliases.
    public static func parsePronunciationRule(_ rule: String) -> (context: String, aliases: [String]) {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", []) }
        let ns = trimmed as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard let match = trailingSoundsLikeBlockRegex.firstMatch(in: trimmed, range: fullRange),
              match.numberOfRanges > 1 else {
            return (trimmed, [])
        }
        let bodyRange = match.range(at: 1)
        guard bodyRange.location != NSNotFound else { return (trimmed, []) }
        let body = ns.substring(with: bodyRange)

        var aliases: [String] = []
        var seen = Set<String>()
        func addAlias(_ raw: String) {
            let cleaned = raw
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'‘’\"“”.,!?;:")))
            let key = cleanAlnum(cleaned)
            if !key.isEmpty && seen.insert(key).inserted {
                aliases.append(cleaned)
            }
        }

        let nsBody = body as NSString
        let quoted = quotedHintRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
        if !quoted.isEmpty {
            for qm in quoted where qm.numberOfRanges > 1 {
                let r = qm.range(at: 1)
                if r.location != NSNotFound {
                    addAlias(nsBody.substring(with: r))
                }
            }
        } else {
            for piece in body.split(separator: ",") {
                addAlias(String(piece))
            }
        }

        let prefix = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
        return (prefix, aliases)
    }

    /// Combines semantic context and explicit pronunciation aliases back into the canonical,
    /// backward-compatible rule format understood by all local & cloud cleanup providers.
    public static func formatPronunciationRule(context: String, aliases: [String]) -> String {
        let cleanContext = context.trimmingCharacters(in: .whitespacesAndNewlines)
        var deduped: [String] = []
        var seen = Set<String>()
        for raw in aliases {
            let cleaned = raw
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'‘’\"“”.,!?;:")))
            let key = cleanAlnum(cleaned)
            if !key.isEmpty && seen.insert(key).inserted {
                deduped.append(cleaned)
            }
        }
        guard !deduped.isEmpty else { return cleanContext }
        let quotedList = deduped.map { "\u{2018}\($0)\u{2019}" }.joined(separator: ", ")
        let suffix = "(sounds like \(quotedList))"
        if cleanContext.isEmpty {
            return suffix
        }
        return "\(cleanContext) \(suffix)"
    }

    /// Normalizes raw ASR output from the Dictionary pronunciation mic and determines whether it
    /// differs meaningfully from `targetTerm` (so exact matches aren't added redundantly).
    public static func normalizePronunciationCapture(
        rawTranscript: String,
        targetTerm: String
    ) -> PronunciationCaptureOutcome {
        let trimmed = rawTranscript
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?;:\"'‘’“”")))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let heardKey = cleanAlnum(trimmed)
        guard !heardKey.isEmpty else { return .empty }
        let targetKey = cleanAlnum(targetTerm)
        if !targetKey.isEmpty && heardKey == targetKey {
            return .alreadyExact(trimmed)
        }
        return .captured(trimmed)
    }

    // MARK: - Internal Scoring

    private static func tokenizeWords(_ transcript: String) -> [WordToken] {
        let ns = transcript as NSString
        var tokens: [WordToken] = []
        for m in wordSpanRegex.matches(in: transcript, range: NSRange(location: 0, length: ns.length)) {
            let r = m.range
            let raw = ns.substring(with: r)
            let folded = LocalCleanupPromptBuilder.foldASCII(raw)
            let clean = cleanAlnum(raw)
            guard !clean.isEmpty else { continue }
            let cleanNum = spokenDigits[clean] ?? clean
            tokens.append(WordToken(
                raw: raw,
                folded: folded,
                clean: clean,
                cleanNum: cleanNum,
                start: r.location,
                end: r.location + r.length
            ))
        }
        return tokens
    }

    private static func stripPossessive(_ raw: String) -> (base: String, trimUTF16: Int) {
        if raw.count >= 4 && (raw.hasSuffix("'s") || raw.hasSuffix("\u{2019}s")) {
            return (String(raw.dropLast(2)), 2)
        }
        return (raw, 0)
    }

    private static func buildNgramSpans(
        transcript: String,
        tokens: [WordToken],
        maxN: Int,
        useG2P: Bool
    ) -> [NgramSpan] {
        let ns = transcript as NSString
        var spans: [NgramSpan] = []
        let nTok = tokens.count
        for i in 0..<nTok {
            let maxWidth = min(maxN, nTok - i)
            for width in 1...maxWidth {
                let first = tokens[i]
                let last = tokens[i + width - 1]
                let rawSlice = ns.substring(with: NSRange(location: first.start, length: last.end - first.start))
                if width > 1 && rawSlice.contains(where: { "\n.!?;:".contains($0) }) {
                    break
                }
                let (baseSlice, trim) = stripPossessive(rawSlice)
                let endPos = last.end - trim
                let clean = cleanAlnum(baseSlice)
                if clean.isEmpty { continue }
                if width == 1 && clean.count < 2 { continue }
                let cleanNum: String
                if trim > 0 {
                    let prefixJoined = tokens[i..<(i + width - 1)].map(\.cleanNum).joined()
                    let lastBase = cleanAlnum(stripPossessive(last.raw).base)
                    cleanNum = prefixJoined + (spokenDigits[lastBase] ?? lastBase)
                } else {
                    cleanNum = tokens[i..<(i + width)].map(\.cleanNum).joined()
                }
                spans.append(NgramSpan(
                    raw: baseSlice,
                    start: first.start,
                    end: endPos,
                    clean: clean,
                    cleanNum: cleanNum,
                    useG2P: useG2P
                ))
                // Also preserve the unstripped single-word possessive form in G2P mode so short
                // `-x`/`-s` names misheard as possessives (e.g. "Nick's" -> "Nyx", "Mack's" -> "Max")
                // still match their exact phoneme sequence while real possessives ("Conor's" -> "Conor")
                // continue winning on the stripped base span.
                if useG2P && trim > 0 && width == 1 {
                    let fullClean = cleanAlnum(rawSlice)
                    if fullClean.count >= 2 && fullClean != clean {
                        spans.append(NgramSpan(
                            raw: rawSlice,
                            start: first.start,
                            end: last.end,
                            clean: fullClean,
                            cleanNum: spokenDigits[fullClean] ?? fullClean,
                            useG2P: useG2P
                        ))
                    }
                }
            }
        }
        return spans
    }

    private static func scoreEmailEntry(
        term: String,
        clue: String,
        transcript: String,
        foldedTr: String,
        emailSpans: [(span: String, start: Int, end: Int)],
        emailsByLocal: [String: [String]],
        exactSingleWordVocab: Set<String> = [],
        useG2P: Bool = true
    ) -> RawMatch? {
        guard hasRegexMatch(emailCueRegex, in: foldedTr) else { return nil }
        let parts = LocalCleanupPromptBuilder.foldASCII(term).split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let localPart = String(parts[0])
        let domainPart = String(parts[1])
        let localClean = cleanAlnum(localPart)
        let domDotParts = domainPart.split(separator: ".").map { cleanAlnum(String($0)) }.filter { !$0.isEmpty }
        let domHost = domDotParts.first ?? ""
        let domHostFull = domDotParts.count >= 2 ? domDotParts.dropLast().joined() : domHost
        let domTLD = domDotParts.count >= 2 ? (domDotParts.last ?? "") : ""
        let domClean = cleanAlnum(domainPart)
        let domHostPK1 = LocalCleanupPromptBuilder.phoneticKey(domHostFull)

        var searchSpans = emailSpans
        if searchSpans.isEmpty && transcript.split(whereSeparator: \.isWhitespace).count <= 9 {
            var trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            while trimmed.hasSuffix(".") { trimmed.removeLast() }
            if !trimmed.isEmpty {
                let nsTr = transcript as NSString
                let r = nsTr.range(of: trimmed)
                let start = r.location == NSNotFound ? 0 : r.location
                searchSpans.append((trimmed, start, start + (trimmed as NSString).length))
            }
        }
        guard !searchSpans.isEmpty else { return nil }

        let hasExplicitEmailWord = foldedTr.contains("@") || foldedTr.contains("email") || foldedTr.contains("mail")
        let localSubParts = splitAlnumTokens(localPart)

        var best: RawMatch?
        for (rawSp, spStart, spEnd) in searchSpans {
            let spFold = LocalCleanupPromptBuilder.foldASCII(rawSp)
            let spLocRaw: String
            let spDomRaw: String
            if let atIdx = spFold.lastIndex(of: "@") {
                let rawLocal = String(spFold[..<atIdx])
                if let prevAt = rawLocal.lastIndex(of: "@") {
                    // ASR doubled-local-part stutter (`user@user@gmail.com`): score against the
                    // final local segment while keeping the full span for replacement.
                    spLocRaw = String(rawLocal[rawLocal.index(after: prevAt)...])
                } else {
                    spLocRaw = rawLocal
                }
                spDomRaw = String(spFold[spFold.index(after: atIdx)...])
            } else if let atRange = spFold.range(of: " at ", options: .backwards) {
                spLocRaw = String(spFold[..<atRange.lowerBound])
                spDomRaw = String(spFold[atRange.upperBound...])
            } else if !domainPart.isEmpty && spFold.hasSuffix(domainPart) && spFold.count > domainPart.count + 2 {
                spLocRaw = String(spFold.dropLast(domainPart.count))
                spDomRaw = domainPart
            } else {
                spLocRaw = spFold
                spDomRaw = ""
            }

            // Respect explicitly spoken or literal local-part separators (`dash`/`hyphen`/`plus`/`underscore`):
            // e.g. "Lior dash Bloom dot UK plus events" or `team+billing@mint.dev` must not be hijacked
            // by an old dotted address lacking `-` or a general mailbox lacking `+`.
            if useG2P {
                if spFold.contains("@") {
                    if spLocRaw.contains("-") && !localPart.contains("-") { continue }
                    if spLocRaw.contains("+") && !localPart.contains("+") { continue }
                    if spLocRaw.contains("_") && !localPart.contains("_") { continue }
                } else {
                    let paddedLoc = " " + spLocRaw + " "
                    if (paddedLoc.contains(" dash ") || paddedLoc.contains(" hyphen ")) && !localPart.contains("-") {
                        continue
                    }
                    if paddedLoc.contains(" plus ") && !localPart.contains("+") {
                        continue
                    }
                    if paddedLoc.contains(" underscore ") && !localPart.contains("_") {
                        continue
                    }
                }
            }

            let skipWords: Set<String> = ["dot", "underscore", "dash", "hyphen", "plus"]
            let spLocWords = splitAlnumTokens(spLocRaw).filter { !skipWords.contains($0) }
            let spLocClean = spLocWords.joined()
            let spDomNorm = spDomRaw.replacingOccurrences(of: " dot ", with: ".")
            let spDomDotParts = spDomNorm.split(separator: ".").map { cleanAlnum(String($0)) }.filter { !$0.isEmpty }
            let spDomHostFull = spDomDotParts.count >= 2 ? spDomDotParts.dropLast().joined() : (spDomDotParts.first ?? "")
            let spDomTLD = spDomDotParts.count >= 2 ? (spDomDotParts.last ?? "") : ""
            let spDomClean = cleanAlnum(spDomRaw.replacingOccurrences(of: " dot ", with: ""))

            // Require matching full domain/host labels so subdomains (e.g. `staging.mint.dev`) do NOT
            // falsely score as exact matches for parent domains (`mint.dev`).
            let domExact = !spDomClean.isEmpty && (
                spDomClean == domClean
                    || (!domHostFull.isEmpty && !domTLD.isEmpty && spDomHostFull == domHostFull && spDomTLD == domTLD)
            )

            // Reject explicitly spoken mismatched domains (e.g. spoken `icloud.com` vs saved `gmail.com`,
            // or `staging.mint.dev` vs `mint.dev`), while still permitting close ASR mishearings on
            // the same TLD (e.g. `obian.law` <-> `o-brien.law`).
            if !spDomClean.isEmpty && !domExact {
                let compatibleDomain: Bool = {
                    guard !spDomHostFull.isEmpty, !domHostFull.isEmpty else { return false }
                    if !spDomTLD.isEmpty && !domTLD.isEmpty && spDomTLD != domTLD {
                        return false
                    }
                    // Reject subdomain count mismatch (e.g. `staging.mint.dev` vs `mint.dev`),
                    // comparing dot-delimited domain labels so hyphenated hosts like `o-brien.law`
                    // still compare cleanly against `obian.law`.
                    if spDomDotParts.count != domDotParts.count && spDomDotParts.count >= 2 && domDotParts.count >= 2 {
                        return false
                    }
                    let minHostLen = min(spDomHostFull.count, domHostFull.count)
                    guard minHostLen >= 3 else { return false }
                    let spHostPK1 = LocalCleanupPromptBuilder.phoneticKey(spDomHostFull)
                    if !domHostPK1.isEmpty && spHostPK1 == domHostPK1 {
                        return true
                    }
                    guard spDomHostFull.first == domHostFull.first else { return false }
                    let maxCharDist = minHostLen >= 5 ? 2 : 1
                    if LocalCleanupPromptBuilder.levenshtein(spDomHostFull, domHostFull, maxDistance: maxCharDist) <= maxCharDist {
                        return true
                    }
                    if min(spHostPK1.count, domHostPK1.count) >= 3
                        && LocalCleanupPromptBuilder.levenshtein(spHostPK1, domHostPK1, maxDistance: 1) <= 1 {
                        return true
                    }
                    return false
                }()
                if !compatibleDomain {
                    continue
                }
            }

            let siblings = emailsByLocal[localClean] ?? []
            if !domExact && siblings.count > 1 {
                var anySiblingExact = false
                for sib in siblings where sib != term {
                    let sibParts = LocalCleanupPromptBuilder.foldASCII(sib).split(separator: "@", maxSplits: 1)
                    guard sibParts.count == 2 else { continue }
                    let sibDom = String(sibParts[1])
                    let sibDomClean = cleanAlnum(sibDom)
                    let sibLabels = splitAlnumTokens(sibDom)
                    let sibHostFull = sibLabels.count >= 2 ? sibLabels.dropLast().joined() : (sibLabels.first ?? "")
                    let sibTLD = sibLabels.count >= 2 ? (sibLabels.last ?? "") : ""
                    let matchesSpDom = !spDomClean.isEmpty && (
                        spDomClean == sibDomClean
                            || (!sibHostFull.isEmpty && !sibTLD.isEmpty && spDomHostFull == sibHostFull && spDomTLD == sibTLD)
                    )
                    let matchesFusedSuffix = spDomClean.isEmpty && !sibDom.isEmpty && spFold.hasSuffix(sibDom)
                    if matchesSpDom || matchesFusedSuffix {
                        anySiblingExact = true
                        break
                    }
                }
                if anySiblingExact {
                    continue
                }
            }

            // Reject 1-vowel sibling hijacks (e.g. spoken "Milo dot Grant at redmill dot org" vs
            // saved `mila.grant@redmill.org` when `Milo` is an explicit dictionary entry whose vowel
            // skeleton differs from `mila`).
            if useG2P && !exactSingleWordVocab.isEmpty && spLocClean != localClean && localSubParts.count >= 2 {
                let tailSpWords = spLocWords.count >= localSubParts.count
                    ? Array(spLocWords.suffix(localSubParts.count))
                    : spLocWords
                if tailSpWords.count == localSubParts.count {
                    let conflictsExactSibling = zip(tailSpWords, localSubParts).contains { sw, lp in
                        sw != lp
                            && exactSingleWordVocab.contains(sw)
                            && vowelPhoneticKey(sw) != vowelPhoneticKey(lp)
                    }
                    if conflictsExactSibling {
                        continue
                    }
                }
            }

            var locScore = 0
            if !spLocClean.isEmpty && spLocClean == localClean {
                locScore = 100
            } else if !spLocClean.isEmpty {
                let pkLoc = LocalCleanupPromptBuilder.phoneticKey(localClean)
                let pkSp = LocalCleanupPromptBuilder.phoneticKey(spLocClean)
                let pk2Loc = secondaryPhoneticKey(localClean)
                let pk2Sp = secondaryPhoneticKey(spLocClean)
                if !pkLoc.isEmpty && pkLoc == pkSp {
                    locScore = 90
                } else if !pk2Loc.isEmpty && pk2Loc == pk2Sp {
                    locScore = 85
                } else {
                    let matchedSubWords = spLocWords.filter { $0.count >= 3 && localClean.contains($0) }
                    let subHits = matchedSubWords.count
                    let pkDist = (!pkLoc.isEmpty && !pkSp.isEmpty)
                        ? LocalCleanupPromptBuilder.levenshtein(pkLoc, pkSp, maxDistance: 3)
                        : 9
                    // When a multi-word spoken local-part only matches one substring (e.g. a shared
                    // surname in "Bob Smith" vs `alicesmith`), verify the adjacent unmatched spoken
                    // word(s) phonetically resemble the unmatched portion of `localClean` so a
                    // different family member's name never hijacks another person's saved email,
                    // while tolerating extra leading prose verbs (e.g. "tell shamir webby").
                    let subRemainderCompatible: Bool = {
                        guard subHits >= 1 else { return false }
                        if spLocWords.count <= 1 || subHits == spLocWords.count {
                            return true
                        }
                        guard let firstMatchIdx = spLocWords.firstIndex(where: { $0.count >= 3 && localClean.contains($0) }) else {
                            return false
                        }
                        let matchedWord = spLocWords[firstMatchIdx]
                        guard let matchRange = localClean.range(of: matchedWord) else { return false }
                        let localPrefix = String(localClean[..<matchRange.lowerBound])
                        let localSuffix = String(localClean[matchRange.upperBound...])

                        // Reject ordinary prose phrases preceding a website URL (e.g. "You can
                        // still buy tickets at amber stage dot com" matching `tickets@amberstage.com`).
                        if useG2P && !hasExplicitEmailWord && localPrefix.isEmpty && localSuffix.isEmpty
                            && firstMatchIdx >= 2 && spLocClean.count >= localClean.count * 2 {
                            return false
                        }

                        func partsResemble(_ target: String, _ spoken: String) -> Bool {
                            guard !target.isEmpty, !spoken.isEmpty else { return false }
                            let tPK1 = LocalCleanupPromptBuilder.phoneticKey(target)
                            let sPK1 = LocalCleanupPromptBuilder.phoneticKey(spoken)
                            let tPK2 = secondaryPhoneticKey(target)
                            let sPK2 = secondaryPhoneticKey(spoken)
                            if (!tPK1.isEmpty && tPK1 == sPK1) || (!tPK2.isEmpty && tPK2 == sPK2) {
                                return true
                            }
                            let dist = (!tPK1.isEmpty && !sPK1.isEmpty)
                                ? LocalCleanupPromptBuilder.levenshtein(tPK1, sPK1, maxDistance: 2)
                                : 9
                            if dist <= 1 && min(tPK1.count, sPK1.count) >= 2 {
                                return true
                            }
                            if dist <= 2 && min(tPK1.count, sPK1.count) >= 4 && tPK1.first == sPK1.first {
                                return true
                            }
                            return false
                        }

                        if !localSuffix.isEmpty {
                            let trailingSpoken = spLocWords[(firstMatchIdx + 1)...].joined()
                            if !trailingSpoken.isEmpty && !partsResemble(localSuffix, trailingSpoken) {
                                return false
                            }
                        }
                        if !localPrefix.isEmpty {
                            guard firstMatchIdx > 0 else { return false }
                            let precedingWord = spLocWords[firstMatchIdx - 1]
                            let allPreceding = spLocWords[..<firstMatchIdx].joined()
                            if !partsResemble(localPrefix, precedingWord) && !partsResemble(localPrefix, allPreceding) {
                                return false
                            }
                        }
                        return true
                    }()

                    if subHits >= 1 && subRemainderCompatible && pkDist <= 3 {
                        locScore = 80
                    } else if (pkDist == 1 && pkLoc.count >= 3)
                        || (pkDist == 2 && pkLoc.count >= 6 && pkLoc.first == pkSp.first) {
                        locScore = 70
                    } else if subHits >= 1 && subRemainderCompatible {
                        locScore = 60
                    } else {
                        let locParts = splitAlnumTokens(localPart).filter { $0.count >= 2 }
                        var partHits = 0
                        for lp in locParts {
                            let lpKey = LocalCleanupPromptBuilder.phoneticKey(lp)
                            let hit = spLocWords.contains { sw in
                                guard sw.count >= 2 else { return false }
                                let swKey = LocalCleanupPromptBuilder.phoneticKey(sw)
                                return lpKey == swKey
                                    || (min(lpKey.count, swKey.count) >= 3
                                        && LocalCleanupPromptBuilder.levenshtein(lpKey, swKey, maxDistance: 1) <= 1)
                            }
                            if hit { partHits += 1 }
                        }
                        let isProseURLPhrase = useG2P && !hasExplicitEmailWord && locParts.count == 1
                            && spLocWords.count >= 3 && spLocClean.count >= localClean.count * 2
                        let requiredHits = (locParts.count >= 2 && spLocWords.count >= 2) ? 2 : 1
                        if !isProseURLPhrase && partHits >= requiredHits && !locParts.isEmpty {
                            locScore = 65
                        }
                    }
                }
            }

            guard locScore >= 55 else { continue }
            let domBonus = domExact ? 60 : ((!domHostFull.isEmpty && spFold.contains(domHostFull)) ? 20 : 0)
            let total = locScore + domBonus
            if best == nil || total > best!.score {
                best = RawMatch(
                    start: spStart,
                    end: spEnd,
                    span: rawSp,
                    term: term,
                    clue: clue,
                    score: total,
                    reason: "email_span"
                )
            }
        }
        return best
    }

    private static func scoreNormalEntry(
        term: String,
        clue: String,
        features: LocalCleanupVocabularyIndex.Term,
        ngramSpans: [NgramSpan],
        useG2P: Bool,
        usingIndex: Bool = true
    ) -> [RawMatch] {
        let tClean = features.clean
        guard !tClean.isEmpty else { return [] }
        let hasSpokenSymbol = features.hasSpokenSymbol
        let tExpandedClean = features.expandedClean
        let tPhoneticCleanLen = features.phoneticCleanLength
        let tPK1 = features.pk1
        let tPK2 = features.pk2
        let tVPK = features.vowelKey
        let tPhonemes = features.phonemes
        let hintData = features.hints
        let nTermWords = features.wordCount
        let termHasAcronymUpper = features.hasAcronymUppercase

        var hits: [RawMatch] = []
        for sp in ngramSpans
            where !usingIndex || LocalCleanupVocabularyIndex.couldMatch(features, sp.signature, useG2P: useG2P) {
            let nSpWords = sp.signature.wordCount
            // When the user explicitly spells out 3+ single ASCII letters (e.g. "R E N E", "A B E L",
            // "M I L E S"), only allow acronyms (>=2 uppercase letters like qPCR/JFK/CEO) or explicit
            // pronunciation-hint matches — never overwrite spelled letters with ordinary person names.
            if useG2P && nSpWords >= 3 && !termHasAcronymUpper
                && sp.signature.isSpelledLetters
                && !hintData.contains(where: { $0.clean == sp.clean }) {
                continue
            }
            var bestScore = 0
            var reason = ""

            // 1. Exact clean, spoken-digit normalized, or spoken-symbol expanded match.
            if sp.clean == tClean || sp.cleanNum == tClean
                || (!tExpandedClean.isEmpty && (sp.clean == tExpandedClean || sp.cleanNum == tExpandedClean)) {
                bestScore = 100
                reason = "exact"
            }

            // 2. Clue pronunciation hint match.
            if bestScore < 95 && !hintData.isEmpty {
                for hint in hintData {
                    let (hc, hpk1, hpk2, hph) = (hint.clean, hint.pk1, hint.pk2, hint.phonemes)
                    let nHintWords = hint.wordCount
                    if hc == sp.clean || hc == sp.cleanNum {
                        if 95 > bestScore {
                            bestScore = 95
                            reason = "hint_exact"
                        }
                        break
                    }
                    if useG2P && hph.count >= 2 && hph == sp.phonemes {
                        if 86 > bestScore {
                            bestScore = 86
                            reason = "hint_g2p"
                        }
                    } else if nSpWords <= 3 && !hpk1.isEmpty && hpk1.count >= 2 && hpk1 == sp.pk1
                        && abs(hc.count - sp.clean.count) <= max(3, hc.count / 2) {
                        if 80 > bestScore {
                            bestScore = 80
                            reason = "hint_phonetic"
                        }
                    } else if nSpWords <= 3 && !hpk2.isEmpty && hpk2.count >= 2 && hpk2 == sp.pk2
                        && abs(hc.count - sp.clean.count) <= max(3, hc.count / 2) {
                        if 72 > bestScore {
                            bestScore = 72
                            reason = "hint_phonetic2"
                        }
                    } else if nSpWords == nHintWords
                        && nSpWords <= 3
                        && hc.count >= 5 && sp.clean.count >= 5
                        && hpk1.count >= 4 && sp.pk1.count >= 4
                        && hpk1.first == sp.pk1.first
                        && LocalCleanupPromptBuilder.levenshtein(hpk1, sp.pk1, maxDistance: 1) == 1
                        && LocalCleanupPromptBuilder.levenshtein(hc, sp.clean, maxDistance: 2) <= 2 {
                        if 60 > bestScore {
                            bestScore = 60
                            reason = "hint_fuzzy"
                        }
                    }
                }
            }

            // 3. Exact G2P phoneme match (Niamh == Neve, Siobhan == Shavon, Colonel == kernel, SQL == sequel, C# == C sharp, CI/CD == CI slash CD).
            if useG2P && bestScore < 88 && tPhonemes.count >= 2 && tPhonemes == sp.phonemes {
                // Prevent 1-phoneme/tiny noise while allowing multi-word spoken forms ("C sharp" -> "C#", "P and L" -> "P&L", "S and P 500" -> "S&P 500").
                if nSpWords <= nTermWords + (hasSpokenSymbol ? 2 : 1) {
                    bestScore = 88
                    reason = "g2p_exact"
                }
            }

            // 4-word spans are strictly reserved for exact/digit/symbol/hint-exact/g2p-exact matches above
            // so 4-word prose phrases never trigger loose phonetic skeleton or fuzzy hits.
            if nSpWords >= 4 {
                if bestScore >= 86 {
                    hits.append(RawMatch(
                        start: sp.start,
                        end: sp.end,
                        span: sp.raw,
                        term: term,
                        clue: clue,
                        score: bestScore,
                        reason: reason
                    ))
                }
                continue
            }

            // 3b. Primary phonetic skeleton exact match.
            if bestScore < 85 && tPK1.count >= 2 && tPK1 == sp.pk1 {
                if abs(tPhoneticCleanLen - sp.clean.count) <= max(3, tPhoneticCleanLen / 2) {
                    bestScore = 85
                    reason = "phonetic_exact"
                }
            }

            // 3b2. Spanish X <-> J exact single-position pre-vocalic equivalence in G2P mode
            // (e.g. Ximena <-> Jimena, Xavier <-> Javier, Ximénez <-> Jiménez, México <-> Méjico,
            // Oaxaca <-> Oajaca, Roxas <-> Rojas), excluding digits, ALL-CAPS acronyms, and multi-swaps.
            if useG2P && bestScore < 84
                && nSpWords == 1 && nTermWords == 1
                && tClean.count >= 4 && tClean.count == sp.clean.count
                && tClean != sp.clean
                && !(term.count >= 2 && term == term.uppercased())
                && isASCIIAlpha(tClean) && isASCIIAlpha(sp.clean) {
                let tBytes = Array(tClean.utf8)
                let sBytes = Array(sp.clean.utf8)
                var diffIdx: Int?
                var validXJ = true
                for i in 0..<tBytes.count where tBytes[i] != sBytes[i] {
                    let a = tBytes[i]
                    let b = sBytes[i]
                    let isXJ = (a == UInt8(ascii: "x") && b == UInt8(ascii: "j"))
                        || (a == UInt8(ascii: "j") && b == UInt8(ascii: "x"))
                    if !isXJ || diffIdx != nil {
                        validXJ = false
                        break
                    }
                    diffIdx = i
                }
                if validXJ, let idx = diffIdx, idx + 1 < tBytes.count {
                    let next = tBytes[idx + 1]
                    let isVowel = next == UInt8(ascii: "a")
                        || next == UInt8(ascii: "e")
                        || next == UInt8(ascii: "i")
                        || next == UInt8(ascii: "o")
                        || next == UInt8(ascii: "u")
                    if isVowel {
                        bestScore = 84
                        reason = "spanish_xj_exact"
                    }
                }
            }

            // 3c. Vowel-preserving phonetic match for short vowel-heavy names (Leah <-> Lia).
            if bestScore < 82 && tPK1.count <= 2 && tPhoneticCleanLen >= 2 && sp.clean.count >= 2 {
                let spVPK = sp.vowelKey
                if !tVPK.isEmpty && spVPK == tVPK && abs(tPhoneticCleanLen - sp.clean.count) <= 2 {
                    bestScore = 82
                    reason = "vowel_phonetic_exact"
                }
            }

            // 4. Secondary American-English phonological key match (also <-> Oso, Sean <-> Shawn).
            if bestScore < 75 && tPK2.count >= 2 && tPK2 == sp.pk2 {
                if abs(tPhoneticCleanLen - sp.clean.count) <= max(4, tPhoneticCleanLen / 2 + 1) {
                    bestScore = 75
                    reason = "phonetic2_exact"
                }
            }

            // 4b. Common CLI/tech abbreviation expansion ("kube control" / "cube cuddle" -> "kubectl").
            // Scope strictly to dictionary terms that actually contain the target abbreviation token
            // and match whole spoken words so prose like "controller on" never collides with names.
            if bestScore < 75 && nSpWords == 2 && nTermWords == 1 && tClean.count >= 5 {
                let targetHasAbbr = tClean.contains("ctl") || tClean.contains("cfg") || tClean.contains("lib")
                if !useG2P || targetHasAbbr {
                    let spToks = splitAlnumTokens(LocalCleanupPromptBuilder.foldASCII(sp.raw))
                    let mappedToks = spToks.map { tok -> String in
                        if tok == "control" || (useG2P && (tok == "cuddle" || tok == "cuttle")) {
                            return "ctl"
                        }
                        if tok == "config" { return "cfg" }
                        if tok == "library" { return "lib" }
                        return tok
                    }
                    let spAbbr = mappedToks.joined()
                    if spAbbr != sp.clean,
                       spAbbr == tClean || (LocalCleanupPromptBuilder.phoneticKey(spAbbr) == tPK1 && tPK1.count >= 3) {
                        bestScore = 78
                        reason = "abbr_exact"
                    }
                }
            }

            // 4c. Tight weighted G2P phoneme near-match (e.g. single voicing/vowel shift: Fusus <-> Fuses,
            // or multi-syllable OOV splits like "za relto" -> "Xarelto").
            let allowMultiWordOOVNear = nSpWords <= 3 && nTermWords == 1
                && tPhonemes.count >= 5 && sp.phonemes.count >= 5
                && tPhonemes.first == sp.phonemes.first
                && abs(tClean.count - sp.clean.count) <= 3
                && features.lexiconPhonemes == nil
            if useG2P && bestScore < 76 && min(tPhonemes.count, sp.phonemes.count) >= 3
                && (nSpWords == 1 || nTermWords > 1 || allowMultiWordOOVNear) {
                let phDist = LocalCleanupPhonetics.scaledPhonemeDistance(tPhonemes, sp.phonemes, maxScaledDistance: 2)
                if phDist == 1 {
                    bestScore = 76
                    reason = "g2p_near"
                } else if phDist == 2 && min(tPhonemes.count, sp.phonemes.count) >= 4
                    && tPhonemes.first == sp.phonemes.first {
                    if 68 > bestScore {
                        bestScore = 68
                        reason = "g2p_d1"
                    }
                }
            }

            // 5. Bounded fuzzy phonetic + char distance (strictly requires len(pk) >= 3 on both sides).
            // When the user supplied explicit pronunciation aliases in G2P mode (e.g. Siobhan -> "Shavonne"),
            // suppress weak raw-spelling fuzz against ordinary lexicon words (e.g. "Sloan"), while still
            // permitting tight first-sound OOV near-misses (e.g. "Newyen" -> "Nguyen").
            let allowWeakRawSpellingFuzzy = !(useG2P && !hintData.isEmpty)
            let allowOOVTightFuzzyWithHint = useG2P && !hintData.isEmpty && nSpWords == 1
                && LocalCleanupPhonetics.shared.lookupWord(sp.clean) == nil
            if (allowWeakRawSpellingFuzzy || allowOOVTightFuzzyWithHint) && bestScore < 68 && sp.clean.count >= 3 && tClean.count >= 3 {
                let lenGap = abs(tClean.count - sp.clean.count)
                let maxLenGap = max(3, tClean.count / 2 + 1)
                if lenGap <= maxLenGap {
                    let minPK1 = min(tPK1.count, sp.pk1.count)
                    let minPK2 = min(tPK2.count, sp.pk2.count)
                    let d1 = minPK1 >= 3 ? LocalCleanupPromptBuilder.levenshtein(tPK1, sp.pk1, maxDistance: 2) : 9
                    let d2 = minPK2 >= 3 ? LocalCleanupPromptBuilder.levenshtein(tPK2, sp.pk2, maxDistance: 2) : 9
                    let dPK = min(d1, d2)
                    let cDist = LocalCleanupPromptBuilder.levenshtein(tClean, sp.clean, maxDistance: 4)
                    let firstMatch = (!tPK1.isEmpty && !sp.pk1.isEmpty && tPK1.first == sp.pk1.first)
                        || (!tPK2.isEmpty && !sp.pk2.isEmpty && tPK2.first == sp.pk2.first)
                    let maxCDist = max(3, (max(tClean.count, sp.clean.count) + 1) / 2)
                    if allowOOVTightFuzzyWithHint && !allowWeakRawSpellingFuzzy {
                        if firstMatch && dPK <= 1 && cDist <= 2 && 68 > bestScore {
                            bestScore = 68
                            reason = "phonetic_d1"
                        }
                    } else if dPK == 1 && cDist <= maxCDist {
                        let sc = firstMatch ? 68 : 56
                        if sc > bestScore {
                            bestScore = sc
                            reason = "phonetic_d1"
                        }
                    } else if dPK == 2 && max(minPK1, minPK2) >= 4 && (firstMatch || cDist <= 3) && cDist <= maxCDist + 1 {
                        if 48 > bestScore {
                            bestScore = 48
                            reason = "phonetic_d2"
                        }
                    } else if min(tClean.count, sp.clean.count) >= 5 && cDist <= 2 {
                        if 55 > bestScore {
                            bestScore = 55
                            reason = "char_d2"
                        }
                    }
                }
            }

            if bestScore >= 48 {
                if nSpWords > 1 && nTermWords == 1
                    && (reason == "phonetic_d1" || reason == "phonetic_d2" || reason == "char_d2") {
                    continue
                }
                // For a 1-word dictionary term, do not fuse across an internal comma when any
                // component word is >= 4 chars (e.g. "Connor, I" must not swallow ", I" into Conor),
                // while still allowing short syllable-split homophones like "Oh, so" -> Oso.
                if nSpWords > 1 && nTermWords == 1 && sp.raw.contains(",") && reason != "hint_exact" {
                    let commaWords = splitAlnumTokens(LocalCleanupPromptBuilder.foldASCII(sp.raw))
                    if commaWords.contains(where: { $0.count >= 4 }) {
                        continue
                    }
                }
                // Guard common 2-letter English function words ("is", "at", "in", ...) from colliding
                // with 4+-letter dictionary terms via raw consonant/vowel skeletons (e.g. "is" => Yuzu).
                // Explicit pronunciation hints (`hint_*`) are unaffected.
                if useG2P && nSpWords == 1 && tClean.count >= 4
                    && (reason == "phonetic_exact" || reason == "vowel_phonetic_exact" || reason == "phonetic2_exact")
                    && Self.shortFunctionWords2.contains(sp.clean) {
                    continue
                }
                // Surgical G2P veto on 1-word spans in cmudict.bin:
                // 1) Both term & span in cmudict.bin: veto phonetic_d2/char_d2 when dist > 3 ("anyone" vs "Acorn"),
                //    and phonetic_d1 when dist > 6 ("basically" vs "Vercel").
                // 2) OOV term (synthesized phonemes): veto phonetic_d2/char_d2 when dist > 4 ("thousand" vs "Tailnet"),
                //    and phonetic_d1 when dist > 6.
                // 3) ALL-CAPS acronym (>=4 chars) vs <=3-char common word: veto phonetic_exact when dist >= 4 ("Hop" vs "HIPAA").
                if useG2P && nSpWords == 1 && nTermWords == 1 && hintData.isEmpty,
                   let spanLex = LocalCleanupPhonetics.shared.lookupWord(sp.clean) {
                    if let termLex = features.lexiconPhonemes {
                        if (reason == "phonetic_d2" || reason == "char_d2")
                            && LocalCleanupPhonetics.scaledPhonemeDistance(termLex, spanLex, maxScaledDistance: 3) > 3 {
                            continue
                        }
                        if reason == "phonetic_d1"
                            && LocalCleanupPhonetics.scaledPhonemeDistance(termLex, spanLex, maxScaledDistance: 7) > 6 {
                            continue
                        }
                    } else if tPhonemes.count >= 2 {
                        let oovDist = LocalCleanupPhonetics.scaledPhonemeDistance(tPhonemes, spanLex, maxScaledDistance: 7)
                        if (reason == "phonetic_d2" || reason == "char_d2") && oovDist > 4 {
                            continue
                        }
                        if reason == "phonetic_d1" && oovDist > 6 {
                            continue
                        }
                    }
                    if reason == "phonetic_exact" && tClean.count >= 4 && sp.clean.count <= 3
                        && term == term.uppercased() && Self.isASCIIAlpha(term)
                        && tPhonemes.count >= 2
                        && LocalCleanupPhonetics.scaledPhonemeDistance(tPhonemes, spanLex, maxScaledDistance: 4) >= 4 {
                        continue
                    }
                }
                hits.append(RawMatch(
                    start: sp.start,
                    end: sp.end,
                    span: sp.raw,
                    term: term,
                    clue: clue,
                    score: bestScore,
                    reason: reason
                ))
            }
        }

        // Deduplicate overlapping spans for the SAME dictionary entry.
        // On equal scores, prefer spans matching the term's word count (so single-word "Connor"
        // always beats "Connor a" or "Connor, I" instead of swallowing trailing vowel words).
        hits.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            let aWords = max(1, a.span.split(whereSeparator: \.isWhitespace).count)
            let bWords = max(1, b.span.split(whereSeparator: \.isWhitespace).count)
            let aWordDiff = abs(aWords - nTermWords)
            let bWordDiff = abs(bWords - nTermWords)
            if aWordDiff != bWordDiff { return aWordDiff < bWordDiff }
            let aComma = a.span.contains(",")
            let bComma = b.span.contains(",")
            if aComma != bComma { return !aComma }
            let aLen = a.end - a.start
            let bLen = b.end - b.start
            if aLen != bLen { return nTermWords == 1 ? (aLen < bLen) : (aLen > bLen) }
            return a.start < b.start
        }
        var deduped: [RawMatch] = []
        for h in hits {
            if deduped.contains(where: { !(h.end <= $0.start || h.start >= $0.end) }) {
                continue
            }
            deduped.append(h)
        }
        return deduped
    }

    private struct GluedEmailDictTerm {
        let term: String
        let tClean: String
        let tPK1: String
        let tPK2: String
        let tPhonemes: [UInt8]
        let hintCleans: Set<String>
    }

    /// Synthesizes grounded local-part candidates when ASR glues dictionary names into a single
    /// token inside an unsaved email span (e.g. `"astridwebby at iCloud.com"` -> `"astridwebby" => astridwehbe`),
    /// while skipping known English dictionary words (`webmaster`, `marketing`, `support`, ...) and
    /// refusing ambiguous or competing-spelling decompositions.
    private static func synthesizeGluedEmailLocalPartMatches(
        vocabulary: [String: String],
        analyzed: [String: LocalCleanupVocabularyIndex.Term],
        transcript: String,
        emailSpans: [(span: String, start: Int, end: Int)],
        existingMatches: [RawMatch],
        useG2P: Bool
    ) -> [RawMatch] {
        guard !emailSpans.isEmpty else { return [] }

        var vocabExactClean = Set<String>()
        var dictTerms: [GluedEmailDictTerm] = []
        for term in vocabulary.keys {
            guard let features = analyzed[term] else { continue }
            let tc = features.clean
            if !tc.isEmpty { vocabExactClean.insert(tc) }
            guard !term.contains("@"),
                  !term.contains("/"),
                  !term.contains("."),
                  !term.contains(" "),
                  !term.contains("#"),
                  !term.contains("&"),
                  !term.contains("("),
                  !term.contains(")"),
                  !features.isURL else { continue }
            guard tc.count >= 3, isASCIIAlpha(tc) else { continue }
            let hints = Set(features.hints.map(\.clean).filter { $0.count >= 2 })
            dictTerms.append(GluedEmailDictTerm(
                term: term,
                tClean: tc,
                tPK1: features.pk1,
                tPK2: features.pk2,
                tPhonemes: features.phonemes,
                hintCleans: hints
            ))
        }
        guard !dictTerms.isEmpty else { return [] }

        // Helper: find all strong dictionary matches for a segment, rejecting competing spellings.
        func matchSegment(
            _ seg: String,
            allowExact: Bool,
            allowPhoneticD1: Bool = false
        ) -> (term: GluedEmailDictTerm, score: Int, ambiguous: Bool)? {
            let segPK1 = LocalCleanupPromptBuilder.phoneticKey(seg)
            let segPK2 = secondaryPhoneticKey(seg)
            let segPhonemes = useG2P ? LocalCleanupPhonetics.shared.phonemes(for: seg) : []
            var bestScore = 0
            var matches: [(term: GluedEmailDictTerm, score: Int)] = []

            for dt in dictTerms {
                var sc = 0
                if seg == dt.tClean {
                    sc = 100
                } else if dt.hintCleans.contains(seg) {
                    sc = 95
                } else if useG2P && dt.tPhonemes.count >= 2 && dt.tPhonemes == segPhonemes {
                    sc = 88
                } else if seg.count >= 4 && dt.tClean.count >= 4
                    && dt.tPK1.count >= 2 && dt.tPK1 == segPK1
                    && abs(seg.count - dt.tClean.count) <= 2 {
                    sc = 85
                } else if useG2P && seg.count >= 4 && dt.tClean.count >= 4
                    && min(dt.tPhonemes.count, segPhonemes.count) >= 3
                    && LocalCleanupPhonetics.scaledPhonemeDistance(dt.tPhonemes, segPhonemes, maxScaledDistance: 1) == 1 {
                    sc = 76
                } else if seg.count >= 4 && dt.tClean.count >= 4
                    && dt.tPK2.count >= 3 && dt.tPK2 == segPK2
                    && abs(seg.count - dt.tClean.count) <= max(4, dt.tClean.count / 2 + 1) {
                    sc = 75
                } else if allowPhoneticD1 && seg.count >= 4 && dt.tClean.count >= 4
                    && min(dt.tPK1.count, segPK1.count) >= 3
                    && dt.tPK1.first == segPK1.first
                    && abs(seg.count - dt.tClean.count) <= max(4, dt.tClean.count / 2 + 1)
                    && LocalCleanupPromptBuilder.levenshtein(dt.tPK1, segPK1, maxDistance: 1) == 1 {
                    sc = 68
                }
                guard sc > 0 else { continue }
                matches.append((dt, sc))
                if sc > bestScore { bestScore = sc }
            }
            guard bestScore > 0 else { return nil }
            // Check competing siblings (e.g. Sara vs Sarah) across all strong matches for this segment.
            let nearTop = matches.filter { $0.score >= bestScore - 15 }
            let distinctCleanTargets = Set(nearTop.map(\.term.tClean))
            if distinctCleanTargets.count > 1 {
                return (nearTop[0].term, bestScore, true)
            }
            let winner = nearTop[0]
            if !allowExact && winner.term.tClean == seg {
                return nil
            }
            return (winner.term, winner.score, false)
        }

        let nsTranscript = transcript as NSString
        var results: [RawMatch] = []

        for (rawSp, spStart, spEnd) in emailSpans {
            // Skip spans already claimed by a saved `@` email in the user's dictionary.
            if existingMatches.contains(where: { $0.reason == "email_span" && !(spEnd <= $0.start || spStart >= $0.end) }) {
                continue
            }

            let nsRaw = rawSp as NSString
            let sepLoc: Int
            let atIdx = nsRaw.range(of: "@")
            if atIdx.location != NSNotFound {
                sepLoc = atIdx.location
            } else {
                let spokenAt = nsRaw.range(of: " at ", options: [.backwards, .caseInsensitive])
                guard spokenAt.location != NSNotFound else { continue }
                sepLoc = spokenAt.location
            }
            guard sepLoc > 0 else { continue }

            let rawLocal = nsRaw.substring(to: sepLoc)
            // Take the mailbox local-part token preceding `@` / ` at `, stepping before spoken
            // ` plus <tag>` or literal `+tag` so plus-addressed aliases (e.g. "rozlinpark plus
            // events at red pine dot dev") still decompose their glued base name.
            let localParts = rawLocal.split(whereSeparator: \.isWhitespace)
            guard !localParts.isEmpty else { continue }
            let targetSlice: Substring
            if let plusWordIdx = localParts.lastIndex(where: { $0.lowercased() == "plus" }),
               plusWordIdx > 0,
               plusWordIdx < localParts.count - 1,
               (localParts.count - 1 - plusWordIdx) <= 2,
               !localParts[(plusWordIdx + 1)...].contains(where: { emailLeadStopwords.contains($0.lowercased()) }) {
                targetSlice = localParts[plusWordIdx - 1]
            } else {
                targetSlice = localParts.last!
            }
            let trimmedSlice: Substring
            if let plusCharIdx = targetSlice.firstIndex(of: "+") {
                trimmedSlice = targetSlice[..<plusCharIdx]
            } else {
                trimmedSlice = targetSlice
            }
            let trimmedLocal = String(trimmedSlice)
            // Only decompose a single glued pure ASCII alphabetic token (separator-delimited
            // local-parts already produce individual word spans for normal retrieval).
            // Allow 5-char tokens strictly for single-letter initial + 4-letter surname (`jreed`).
            guard trimmedLocal.count >= 5, trimmedLocal.count <= 36, isASCIIAlpha(trimmedLocal) else {
                continue
            }
            let localLower = trimmedLocal.lowercased()
            if vocabExactClean.contains(localLower) {
                continue
            }
            // Remember whether `localLower` is a known English lexicon word (e.g. "webmaster",
            // "marketing", or surname "rayburn"): Priority 1 never splits known words, while
            // Priority 2 still fires when BOTH halves strongly match distinct dictionary entries
            // (e.g. `Rae` + `Byrne` -> `raebyrne`).
            let isKnownLexiconWord = useG2P && LocalCleanupPhonetics.shared.lookupWord(localLower) != nil

            // Compute exact UTF-16 range directly from `trimmedSlice` inside `rawLocal` so `+tag`
            // suffixes that echo the base local-part (e.g. `rayburn+rayburn2`) never skew the span.
            let localSubRange = NSRange(trimmedSlice.startIndex..<trimmedSlice.endIndex, in: rawLocal)
            guard localSubRange.location != NSNotFound else { continue }
            let locStart = spStart + localSubRange.location
            let locEnd = locStart + localSubRange.length
            let exactSpan = nsTranscript.substring(with: NSRange(location: locStart, length: locEnd - locStart))

            // Skip if a normal dictionary entry already strongly matched this exact token.
            if existingMatches.contains(where: { $0.start == locStart && $0.end == locEnd && $0.score >= 85 }) {
                continue
            }

            struct Proposal {
                let composed: String
                let clue: String
                let priority: Int
                let score: Int
            }
            var proposalsP2: [Proposal] = []
            var proposalsP1: [Proposal] = []
            var sawAmbiguityP2 = false
            var sawAmbiguityP1 = false

            let chars = Array(localLower)
            for split in 1..<chars.count {
                let left = String(chars[0..<split])
                let right = String(chars[split..<chars.count])

                // Priority 2: Both halves match distinct dictionary terms (e.g. "astrid" + "webby" -> "astridwehbe").
                if left.count >= 3 && right.count >= 3 {
                    if let mL = matchSegment(left, allowExact: true, allowPhoneticD1: !isKnownLexiconWord),
                       let mR = matchSegment(right, allowExact: true, allowPhoneticD1: !isKnownLexiconWord),
                       mL.term.tClean != mR.term.tClean,
                       (isKnownLexiconWord ? (min(mL.score, mR.score) >= 88) : (max(mL.score, mR.score) >= 85)) {
                        if mL.ambiguous || mR.ambiguous {
                            sawAmbiguityP2 = true
                        } else if mL.term.tClean != left || mR.term.tClean != right {
                            proposalsP2.append(Proposal(
                                composed: mL.term.tClean + mR.term.tClean,
                                clue: "\(mL.term.term) + \(mR.term.term)",
                                priority: 2,
                                score: 112
                            ))
                        }
                        continue
                    }
                }

                guard !isKnownLexiconWord else { continue }

                // Priority 1: Single-letter initial or real English word + strongly matched >=4-char dictionary term
                // (e.g. "johnwebby" -> "johnwehbe", "jwebby" -> "jwehbe", "jreed" -> "jreid").
                let leftIsWordAnchor = left.count == 1
                    || (left.count >= 3 && useG2P && LocalCleanupPhonetics.shared.lookupWord(left) != nil)
                let minP1Score = trimmedLocal.count == 5 ? 88 : 0
                if leftIsWordAnchor && right.count >= 4,
                   let mR = matchSegment(right, allowExact: false),
                   mR.term.tClean.count >= 4,
                   mR.score >= minP1Score {
                    if mR.ambiguous {
                        sawAmbiguityP1 = true
                    } else {
                        proposalsP1.append(Proposal(
                            composed: left + mR.term.tClean,
                            clue: mR.term.term,
                            priority: 1,
                            score: 108
                        ))
                    }
                }

                let rightIsWordAnchor = right.count >= 3 && useG2P && LocalCleanupPhonetics.shared.lookupWord(right) != nil
                if trimmedLocal.count >= 6 && rightIsWordAnchor && left.count >= 4,
                   let mL = matchSegment(left, allowExact: false),
                   mL.term.tClean.count >= 4 {
                    if mL.ambiguous {
                        sawAmbiguityP1 = true
                    } else {
                        proposalsP1.append(Proposal(
                            composed: mL.term.tClean + right,
                            clue: mL.term.term,
                            priority: 1,
                            score: 108
                        ))
                    }
                }
            }

            let chosenProposals: [Proposal]
            if !proposalsP2.isEmpty || sawAmbiguityP2 {
                guard !sawAmbiguityP2 else { continue }
                chosenProposals = proposalsP2
            } else {
                guard !sawAmbiguityP1, !proposalsP1.isEmpty else { continue }
                chosenProposals = proposalsP1
            }
            let uniqueTargets = Set(chosenProposals.map(\.composed))
            guard uniqueTargets.count == 1, let winner = chosenProposals.first else {
                continue
            }

            results.append(RawMatch(
                start: locStart,
                end: locEnd,
                span: exactSpan,
                term: winner.composed,
                clue: winner.clue,
                score: winner.score,
                reason: "composed_email_local"
            ))
        }

        return results
    }

    // MARK: - Dynamic Domain / URL Matching

    private static let shortFunctionWords2: Set<String> = [
        "is", "at", "in", "on", "to", "of", "or", "as", "by", "an",
        "it", "if", "be", "do", "go", "so", "up", "no", "my", "we", "he", "me", "us",
    ]

    private static let nonDomainCodeExtensions: Set<String> = [
        "js", "ts", "jsx", "tsx", "mjs", "cjs", "vue", "css", "scss", "html",
        "json", "yaml", "yml", "toml", "swift", "cpp", "hpp", "java", "rb", "php",
        "txt", "pdf", "png", "jpg", "jpeg", "svg", "mp3", "mp4", "wav", "m4a",
        "dmg", "pkg", "exe", "dll", "ipa",
    ]

    /// Extracts the lowercase TLD from a single-token domain/URL dictionary term (e.g.
    /// `"szymanski.design"` -> `"design"`, `"pinecrestlabs.io/docs"` -> `"io"`).
    /// Excludes non-TLD code/framework/file extensions (e.g. `Next.js`, `Node.js`) so they
    /// match through normal phonetic retrieval when spoken without `"dot"`.
    private static func domainTLD(of term: String) -> String? {
        guard !term.contains(" "), !term.contains("@") else { return nil }
        var host = term.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "www."] {
            if host.lowercased().hasPrefix(prefix) {
                host = String(host.dropFirst(prefix.count))
            }
        }
        if let slash = host.firstIndex(of: "/") {
            host = String(host[..<slash])
        }
        let nsHost = host as NSString
        guard let match = domainHostLabelRegex.firstMatch(
            in: host,
            range: NSRange(location: 0, length: nsHost.length)
        ), match.numberOfRanges > 1 else {
            return nil
        }
        let tldRange = match.range(at: 1)
        guard tldRange.location != NSNotFound else { return nil }
        let labels = host.split(separator: ".")
        guard labels.count >= 2, labels[0].count >= 2 else { return nil }
        let tld = nsHost.substring(with: tldRange).lowercased()
        if nonDomainCodeExtensions.contains(tld) {
            return nil
        }
        return tld
    }

    private static func hasDomainCue(forTLD tld: String, in foldedTranscript: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: tld)
        let pattern = #"(?:\.|\bdot\s+)"# + escaped + #"\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        return hasRegexMatch(regex, in: foldedTranscript)
    }

    private static func scoreDomainEntry(
        term: String,
        clue: String,
        tld: String,
        transcript: String,
        useG2P: Bool
    ) -> RawMatch? {
        let escapedTLD = NSRegularExpression.escapedPattern(for: tld)
        let literalPattern = #"\b(?:https?://)?(?:www\.)?[A-Za-z0-9\u00C0-\u024F_-]{2,}(?:\.[A-Za-z0-9\u00C0-\u024F_-]+)*\."#
            + escapedTLD + #"(?:/[A-Za-z0-9._~/-]*)?\b"#
        let spokenPattern = #"\b(?:https?\s+colon\s+slash\s+slash\s+)?[A-Za-z0-9\u00C0-\u024F]+(?:\s+(?:dot|dash|[A-Za-z0-9\u00C0-\u024F]+)){0,4}\s+dot\s+"#
            + escapedTLD + #"(?:\s+slash\s+[A-Za-z0-9_-]+){0,3}\b"#

        let nsTr = transcript as NSString
        let fullRange = NSRange(location: 0, length: nsTr.length)
        var spans: [(span: String, start: Int, end: Int)] = []
        if let litRegex = try? NSRegularExpression(pattern: literalPattern, options: [.caseInsensitive]) {
            for m in litRegex.matches(in: transcript, range: fullRange) {
                let r = m.range
                spans.append((nsTr.substring(with: r), r.location, r.location + r.length))
            }
        }
        if let spRegex = try? NSRegularExpression(pattern: spokenPattern, options: [.caseInsensitive]) {
            for m in spRegex.matches(in: transcript, range: fullRange) {
                let r = m.range
                let s = r.location
                let e = r.location + r.length
                if !spans.contains(where: { !(e <= $0.start || s >= $0.end) }) {
                    let fullSpan = nsTr.substring(with: r)
                    spans.append((fullSpan, s, e))
                    // Spoken URLs can pull up to 4 preceding prose words (e.g. "Check pinecrestlabs dot io").
                    // Add suffix slices starting at each word before " dot <tld>" so the tight host span wins.
                    let nsFull = fullSpan as NSString
                    let dotRange = nsFull.range(of: " dot ", options: [.backwards, .caseInsensitive])
                    if dotRange.location != NSNotFound && dotRange.location > 0 {
                        let leftPart = nsFull.substring(to: dotRange.location)
                        let nsLeft = leftPart as NSString
                        let wordMatches = wordSpanRegex.matches(
                            in: leftPart,
                            range: NSRange(location: 0, length: nsLeft.length)
                        )
                        if wordMatches.count > 1 {
                            for idx in 1..<wordMatches.count {
                                let delta = wordMatches[idx].range.location
                                let subStart = s + delta
                                let subSpan = nsTr.substring(with: NSRange(location: subStart, length: e - subStart))
                                spans.append((subSpan, subStart, e))
                            }
                        }
                    }
                }
            }
        }
        guard !spans.isEmpty else { return nil }

        let tStripped = stripURLSchemeAndWWW(term)
        let tClean = cleanAlnum(tStripped)
        let tHostPart = tStripped.split(separator: "/").first.map(String.init) ?? tStripped
        let tPathPart = tStripped.firstIndex(of: "/").map { String(tStripped[$0...]).lowercased() } ?? ""
        let tHostBase = tHostPart.split(separator: ".").dropLast().joined(separator: "")
        let tHostPK1 = LocalCleanupPromptBuilder.phoneticKey(tHostBase)
        let tHostPK2 = secondaryPhoneticKey(tHostBase)
        let tHostPh = useG2P ? LocalCleanupPhonetics.shared.phonemes(for: tHostBase) : []
        let hintBases = extractPronunciationHints(from: clue).map { cleanAlnum($0) }.filter { !$0.isEmpty }

        var best: RawMatch?
        for (rawSp, s, e) in spans {
            let normalized = rawSp
                .replacingOccurrences(of: " dot ", with: ".", options: .caseInsensitive)
                .replacingOccurrences(of: " slash ", with: "/", options: .caseInsensitive)
                .replacingOccurrences(of: " dash ", with: "-", options: .caseInsensitive)
            let strippedSp = stripURLSchemeAndWWW(normalized)
            let spClean = cleanAlnum(strippedSp)
            let spHostPart = strippedSp.split(separator: "/").first.map(String.init) ?? strippedSp
            let spPathPart = strippedSp.firstIndex(of: "/").map { String(strippedSp[$0...]).lowercased() } ?? ""
            let spHostBase = cleanAlnum(spHostPart.split(separator: ".").dropLast().joined(separator: ""))

            // Never rewrite a verbatim literal URL route on the exact same host to a different route
            // (e.g. literal `orbit.dev/guide` must not be matched to saved `orbit.dev/guides`).
            if rawSp.contains("/") && !tPathPart.isEmpty && !spPathPart.isEmpty
                && spHostBase == cleanAlnum(tHostBase) && spPathPart != tPathPart {
                continue
            }

            var score = 0
            if spClean == tClean {
                score = 120
            } else if !spHostBase.isEmpty && !tHostBase.isEmpty {
                let cDist = LocalCleanupPromptBuilder.levenshtein(tClean, spClean, maxDistance: 3)
                let hostPK1 = LocalCleanupPromptBuilder.phoneticKey(spHostBase)
                let hostPK2 = secondaryPhoneticKey(spHostBase)
                let hostPh = useG2P ? LocalCleanupPhonetics.shared.phonemes(for: spHostBase) : []
                if cDist <= 3 {
                    score = 115
                } else if (!tHostPK1.isEmpty && hostPK1 == tHostPK1)
                    || (!tHostPK2.isEmpty && hostPK2 == tHostPK2)
                    || (useG2P && tHostPh.count >= 2 && LocalCleanupPhonetics.scaledPhonemeDistance(tHostPh, hostPh, maxScaledDistance: 2) <= 2)
                    || hintBases.contains(where: { LocalCleanupPromptBuilder.phoneticKey($0) == hostPK1 }) {
                    score = 112
                }
            }
            guard score >= 110 else { continue }
            if best == nil
                || score > best!.score
                || (score == best!.score && (e - s) < (best!.end - best!.start)) {
                best = RawMatch(start: s, end: e, span: rawSp, term: term, clue: clue, score: score, reason: "url_span")
            }
        }
        return best
    }

    private static func stripURLSchemeAndWWW(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "www."] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
            }
        }
        return s
    }

    static func isURLTerm(_ term: String, useG2P: Bool) -> Bool {
        let lower = term.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return true
        }
        if hasRegexMatch(urlTermTLDRegex, in: term) {
            return true
        }
        if useG2P && domainTLD(of: term) != nil {
            return true
        }
        return false
    }

    internal static func protectedEmailAndURLRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var ranges: [NSRange] = []
        for m in snapEmailRegex.matches(in: text, range: full) {
            ranges.append(m.range)
        }
        for m in snapURLRegex.matches(in: text, range: full) {
            ranges.append(m.range)
        }
        for m in snapHandleRegex.matches(in: text, range: full) {
            ranges.append(m.range)
        }
        return ranges
    }

    private static func rangeOverlapsAny(_ range: NSRange, _ protected: [NSRange]) -> Bool {
        let start = range.location
        let end = range.location + range.length
        for p in protected {
            let pStart = p.location
            let pEnd = p.location + p.length
            if start < pEnd && end > pStart {
                return true
            }
        }
        return false
    }

    // MARK: - Utilities

    private static func collapseConsecutive(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var prev: Character?
        for ch in s where ch != prev {
            out.append(ch)
            prev = ch
        }
        return out
    }

    static func asciiWords(in text: String) -> [String] {
        splitAlnumTokens(LocalCleanupPromptBuilder.foldASCII(text))
    }

    static func wordCount(in term: String) -> Int {
        max(1, wordSpanRegex.numberOfMatches(in: term, range: NSRange(location: 0, length: (term as NSString).length)))
    }

    private static func splitAlnumTokens(_ foldedASCII: String) -> [String] {
        var words: [String] = []
        var current = ""
        for byte in foldedASCII.utf8 {
            if (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) {
                current.append(Character(UnicodeScalar(byte)))
            } else if !current.isEmpty {
                words.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    private static func hasRegexMatch(_ regex: NSRegularExpression, in text: String) -> Bool {
        let ns = text as NSString
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func replaceRegex(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let ns = text as NSString
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: template
        )
    }
}
