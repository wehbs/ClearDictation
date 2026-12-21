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
    ]

    private static let emailTLDs: [String] = [
        "ai", "app", "ca", "co", "com", "dev", "edu", "gov", "health", "io",
        "law", "me", "net", "org", "tech", "uk", "us", "xyz",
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
        pattern: #"\b([A-Za-z0-9\u00C0-\u024F'\u2019]+(?:\s+(?:dot|underscore|dash|hyphen|[A-Za-z0-9\u00C0-\u024F'\u2019]+)){0,4}\s+at\s+[A-Za-z0-9\u00C0-\u024F]+(?:\s+[A-Za-z0-9\u00C0-\u024F]+){0,2}(?:\s+dot\s+|\.)(?:"# + tldAlternation + #"))\b"#,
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
        pattern: #"(@|\bat\s+[a-z0-9]+(?:\s+[a-z0-9]+){0,2}(?:\s+dot\s+|\.)(?:"# + tldAlternation + #")\b|\b[a-z0-9._%+-]{4,}\.(?:"# + tldAlternation + #")\b|\b(?:gmail|icloud|outlook|yahoo|fastmail|proton|protonmail|hotmail)\b|\bemail\b)"#,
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
        pattern: #"['\u2018\u2019"\u201C\u201D/]([A-Za-z0-9\u00C0-\u024F ]{2,28})['\u2018\u2019"\u201C\u201D/]"#
    )
    private static let parenQuotedRegex = try! NSRegularExpression(
        pattern: #"\([^)]*['\u2018\u2019"\u201C\u201D]([A-Za-z0-9\u00C0-\u024F ]{2,28})['\u2018\u2019"\u201C\u201D][^)]*\)"#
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
    private static let snapWordRegex = try! NSRegularExpression(pattern: #"\b[A-Za-z\u00C0-\u024F']{3,}\b"#)
    private static let snapEmailRegex = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
    private static let snapURLRegex = try! NSRegularExpression(pattern: #"[A-Za-z0-9.-]+\.[A-Za-z]{2,}(?:/[A-Za-z0-9._~/-]*)?"#)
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
                    var piece = tail.split(
                        maxSplits: 1,
                        omittingEmptySubsequences: false,
                        whereSeparator: { ",;).!?".contains($0) }
                    ).first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    piece = replaceRegex(leadArticleRegex, in: piece, with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let wordCount = piece.split(whereSeparator: \.isWhitespace).count
                    if wordCount >= 1 && wordCount <= 3 {
                        addHint(piece)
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
        let ngramSpans = buildNgramSpans(transcript: transcript, tokens: tokens, maxN: 3, useG2P: useG2P)

        // Pre-extract literal and spoken email spans.
        var emailSpans: [(span: String, start: Int, end: Int)] = []
        for m in literalEmailRegex.matches(in: transcript, range: fullRange) {
            let r = m.range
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

        var rawMatches: [RawMatch] = []
        for (term, clue) in vocabulary {
            if term.contains("@") {
                if let match = scoreEmailEntry(
                    term: term,
                    clue: clue,
                    transcript: transcript,
                    foldedTr: foldedTr,
                    emailSpans: emailSpans,
                    emailsByLocal: emailsByLocal
                ) {
                    rawMatches.append(match)
                }
            } else if !term.contains(" ") && Self.isURLTerm(term, useG2P: useG2P) {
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
                    rawMatches.append(contentsOf: scoreNormalEntry(term: term, clue: clue, ngramSpans: ngramSpans, useG2P: useG2P))
                }
            } else {
                rawMatches.append(contentsOf: scoreNormalEntry(term: term, clue: clue, ngramSpans: ngramSpans, useG2P: useG2P))
            }
        }

        // Synthesize grounded local-part candidates for unsaved glued email local-parts composed
        // from dictionary names (e.g. "astridwebby at iCloud.com" -> "astridwebby" => astridwehbe)
        // when no saved `@` email matched the span.
        rawMatches.append(contentsOf: synthesizeGluedEmailLocalPartMatches(
            vocabulary: vocabulary,
            transcript: transcript,
            emailSpans: emailSpans,
            existingMatches: rawMatches,
            useG2P: useG2P
        ))

        guard !rawMatches.isEmpty else { return [] }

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
        for item in rawMatches {
            if byTermDedup.contains(where: { $0.term == item.term && !(item.end <= $0.start || item.start >= $0.end) }) {
                continue
            }
            byTermDedup.append(item)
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
            for item in cl {
                if hasStrongEmail && item.reason != "email_span" {
                    continue
                }
                if hasStrongURL && item.reason != "url_span" {
                    continue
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
                // against an exact sibling on the same span (e.g. Alisha/Alicia, Zackary/Zachary,
                // Nikolas/Nicholas, Freyja/Freya, Kowalski/Kovalski).
                let isExactSiblingPhoneticD1 = topReason == "exact" && item.reason == "phonetic_d1" && item.score >= 68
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
                kept.append(item)
                if kept.count >= maxPerSpan {
                    break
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

        return finalItems.enumerated().map { offset, item in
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
        var out = output

        // 1. Glued FirstLast split guard (e.g. "Shamirwehbe" -> "Shamir Wehbe").
        // Guard against email/URL delimiters (`@`, `.`, `/`, `_`, `%`, `+`, `-`) so valid emails
        // and domains like `shamirwehbe@gmail.com` or `shamirwehbe.com` are never split.
        let nameTerms = candidates.map(\.term).filter {
            !$0.contains("@") && !$0.contains("/") && !$0.contains(" ") && $0.count >= 3
        }
        for a in nameTerms {
            for b in nameTerms where a != b {
                let glued = (a + b).lowercased()
                guard !rawWordsLower.contains(glued) else { continue }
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

        // 2. Near-miss silent-letter / transposition / same-domain email snap for actively edited words.
        for c in candidates {
            let term = c.term
            if term.contains(" ") || term.count < 3 { continue }
            if out.contains(term) { continue }

            // 2a. Email / URL near-miss snap (only if the model actually emitted an email/URL token).
            if term.contains("@") || Self.isURLTerm(term, useG2P: true) {
                let regex = term.contains("@") ? snapEmailRegex : snapURLRegex
                let tLow = term.lowercased()
                let tDomain = term.contains("@") ? tLow.split(separator: "@", maxSplits: 1).last.map(String.init) : nil
                let nsOut = out as NSString
                for m in regex.matches(in: out, range: NSRange(location: 0, length: nsOut.length)) {
                    let w = nsOut.substring(with: m.range)
                    if candTermsExact.contains(w) || rawWordsLower.contains(w.lowercased()) {
                        continue
                    }
                    let wLow = w.lowercased()
                    if LocalCleanupPromptBuilder.levenshtein(wLow, tLow, maxDistance: 2) <= 2 {
                        if let tDomain {
                            let wDomain = wLow.split(separator: "@", maxSplits: 1).last.map(String.init)
                            if wDomain != tDomain { continue }
                        }
                        out = nsOut.replacingCharacters(in: m.range, with: term)
                        break
                    }
                }
                continue
            }

            let tClean = cleanAlnum(term)
            let tPK1 = LocalCleanupPromptBuilder.phoneticKey(term)
            let tPK2 = secondaryPhoneticKey(term)
            let tSorted = tClean.sorted()
            let tFirstLower = term.first?.lowercased()

            let nsOut = out as NSString
            let protected = protectedEmailAndURLRanges(in: out)
            for m in snapWordRegex.matches(in: out, range: NSRange(location: 0, length: nsOut.length)) {
                guard !rangeOverlapsAny(m.range, protected) else { continue }
                let w = nsOut.substring(with: m.range)
                if candTermsExact.contains(w) || rawWordsLower.contains(w.lowercased()) {
                    continue
                }
                let wClean = cleanAlnum(w)
                if wClean.count < 3 || abs(wClean.count - tClean.count) > 2 {
                    continue
                }
                let cDist = LocalCleanupPromptBuilder.levenshtein(wClean, tClean, maxDistance: 2)
                let sameAnagram = (wClean.count == tClean.count && wClean.sorted() == tSorted && cDist <= 2)
                let samePhonetic = (!tPK1.isEmpty && LocalCleanupPromptBuilder.phoneticKey(w) == tPK1)
                    || (!tPK2.isEmpty && secondaryPhoneticKey(w) == tPK2)
                let droppedInitialDigraphH: Bool = {
                    guard cDist == 1, tClean.count >= 4, wClean.count == tClean.count - 1 else { return false }
                    for prefix in ["sh", "ch", "th", "wh", "kh"] {
                        if tClean.hasPrefix(prefix) {
                            let withoutH = String(prefix.prefix(1)) + String(tClean.dropFirst(2))
                            if wClean == withoutH { return true }
                        }
                    }
                    return false
                }()
                if (cDist == 1 && samePhonetic) || (sameAnagram && w.first?.lowercased() == tFirstLower) || droppedInitialDigraphH {
                    out = nsOut.replacingCharacters(in: m.range, with: term)
                    break
                }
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

        func isStandaloneEmailMatch(_ range: NSRange) -> Bool {
            guard let swiftRange = Range(range, in: output) else { return false }
            // Reject matches glued to a preceding Unicode letter (e.g. `césar@company.com`),
            // `@` (e.g. `@webe@mastodon.social`), `/` or `:` (URL userinfo).
            if swiftRange.lowerBound > output.startIndex {
                let prevChar = output[output.index(before: swiftRange.lowerBound)]
                if prevChar.isLetter || prevChar.isNumber || "@/:_%+-".contains(prevChar) {
                    return false
                }
            }
            // Reject URLs containing `://` or a path `/...` in the same whitespace token.
            var tokStart = swiftRange.lowerBound
            while tokStart > output.startIndex {
                let before = output.index(before: tokStart)
                if output[before].isWhitespace { break }
                tokStart = before
            }
            var tokEnd = swiftRange.upperBound
            while tokEnd < output.endIndex && !output[tokEnd].isWhitespace {
                tokEnd = output.index(after: tokEnd)
            }
            let token = output[tokStart..<tokEnd]
            if token.contains("://") || token.contains("/") {
                return false
            }
            return true
        }

        let mutable = NSMutableString(string: output)
        var changed = false
        for m in emailMatches.reversed() {
            guard isStandaloneEmailMatch(m.range) else { continue }
            let email = nsOut.substring(with: m.range)
            let emailLow = email.lowercased()
            if candTermsLowerExact.contains(emailLow) || rawLower.contains(emailLow) {
                continue
            }
            guard let atIdx = email.firstIndex(of: "@") else { continue }
            let local = String(email[..<atIdx])
            let domain = String(email[atIdx...])

            let nsLocal = local as NSString
            let runMatches = emailAlphaRunRegex.matches(
                in: local,
                range: NSRange(location: 0, length: nsLocal.length)
            )
            guard !runMatches.isEmpty else { continue }
            let exactRunsLower = Set(runMatches.map { nsLocal.substring(with: $0.range).lowercased() })
            let mutableLocal = NSMutableString(string: local)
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
                mutable.replaceCharacters(in: m.range, with: (mutableLocal as String) + domain)
                changed = true
            }
        }
        return changed ? (mutable as String) : output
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
                    pk1: LocalCleanupPromptBuilder.phoneticKey(baseSlice),
                    pk2: secondaryPhoneticKey(baseSlice),
                    phonemes: useG2P ? LocalCleanupPhonetics.shared.phonemes(for: baseSlice) : []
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
                            pk1: LocalCleanupPromptBuilder.phoneticKey(rawSlice),
                            pk2: secondaryPhoneticKey(rawSlice),
                            phonemes: LocalCleanupPhonetics.shared.phonemes(for: rawSlice)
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
        emailsByLocal: [String: [String]]
    ) -> RawMatch? {
        guard hasRegexMatch(emailCueRegex, in: foldedTr) else { return nil }
        let parts = LocalCleanupPromptBuilder.foldASCII(term).split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let localPart = String(parts[0])
        let domainPart = String(parts[1])
        let localClean = cleanAlnum(localPart)
        let domLabels = splitAlnumTokens(domainPart)
        let domHost = domLabels.first ?? ""
        let domHostFull = domLabels.count >= 2 ? domLabels.dropLast().joined() : domHost
        let domTLD = domLabels.count >= 2 ? (domLabels.last ?? "") : ""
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

        var best: RawMatch?
        for (rawSp, spStart, spEnd) in searchSpans {
            let spFold = LocalCleanupPromptBuilder.foldASCII(rawSp)
            let spLocRaw: String
            let spDomRaw: String
            if let atIdx = spFold.firstIndex(of: "@") {
                spLocRaw = String(spFold[..<atIdx])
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

            let skipWords: Set<String> = ["dot", "underscore", "dash", "hyphen"]
            let spLocWords = splitAlnumTokens(spLocRaw).filter { !skipWords.contains($0) }
            let spLocClean = spLocWords.joined()
            let spDomNorm = spDomRaw.replacingOccurrences(of: " dot ", with: ".")
            let spDomDotParts = spDomNorm.split(separator: ".").map { cleanAlnum(String($0)) }.filter { !$0.isEmpty }
            let spDomHostFull = spDomDotParts.count >= 2 ? spDomDotParts.dropLast().joined() : (spDomDotParts.first ?? "")
            let spDomTLD = spDomDotParts.count >= 2 ? (spDomDotParts.last ?? "") : ""
            let spDomClean = cleanAlnum(spDomRaw.replacingOccurrences(of: " dot ", with: ""))

            let domExact = !spDomClean.isEmpty && (
                spDomClean == domClean
                    || (!domHostFull.isEmpty && !domTLD.isEmpty && spDomHostFull == domHostFull && spDomTLD == domTLD)
                    || (!domHost.isEmpty && !domTLD.isEmpty && domLabels.count == 2 && spDomRaw.contains(domHost) && spDomRaw.contains(domTLD))
            )

            // Reject explicitly spoken mismatched domains (e.g. spoken `icloud.com` vs saved `gmail.com`),
            // while still permitting close ASR mishearings on the same TLD (e.g. `obian.law` <-> `o-brien.law`).
            if !spDomClean.isEmpty && !domExact {
                let compatibleDomain: Bool = {
                    guard !spDomHostFull.isEmpty, !domHostFull.isEmpty else { return false }
                    if !spDomTLD.isEmpty && !domTLD.isEmpty && spDomTLD != domTLD {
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
                    let matchesSpDom = !spDomClean.isEmpty && (
                        spDomClean == sibDomClean
                            || (sibLabels.count >= 2 && spDomRaw.contains(sibLabels[0]) && spDomRaw.contains(sibLabels.last!))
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
                        let requiredHits = (locParts.count >= 2 && spLocWords.count >= 2) ? 2 : 1
                        if partHits >= requiredHits && !locParts.isEmpty {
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
        ngramSpans: [NgramSpan],
        useG2P: Bool
    ) -> [RawMatch] {
        let tClean = cleanAlnum(term)
        guard !tClean.isEmpty else { return [] }
        // For ampersand terms ("AT&T", "P&L", "R&D") in G2P mode, compute phonetic keys against the
        // spoken "and" expansion ("AT and T", "P and L") so stripping "&" doesn't collapse "AT&T"
        // into "AT" and falsely match the ordinary preposition "at".
        let phoneticTerm = (useG2P && term.contains("&"))
            ? term.replacingOccurrences(of: "&", with: " and ")
            : term
        let tPhoneticCleanLen = cleanAlnum(phoneticTerm).count
        let tPK1 = LocalCleanupPromptBuilder.phoneticKey(phoneticTerm)
        let tPK2 = secondaryPhoneticKey(phoneticTerm)
        let tVPK = vowelPhoneticKey(phoneticTerm)
        let tPhonemes = useG2P ? LocalCleanupPhonetics.shared.phonemes(for: term) : []
        let hints = extractPronunciationHints(from: clue)
        let hintData: [(hc: String, hpk1: String, hpk2: String, hph: [UInt8])] = hints.compactMap { h in
            let hc = cleanAlnum(h)
            guard !hc.isEmpty else { return nil }
            return (
                hc,
                LocalCleanupPromptBuilder.phoneticKey(h),
                secondaryPhoneticKey(h),
                useG2P ? LocalCleanupPhonetics.shared.phonemes(for: h) : []
            )
        }
        let nsTerm = term as NSString
        let nTermWords = max(1, wordSpanRegex.numberOfMatches(in: term, range: NSRange(location: 0, length: nsTerm.length)))

        var hits: [RawMatch] = []
        for sp in ngramSpans {
            var bestScore = 0
            var reason = ""

            // 1. Exact clean or spoken-digit normalized match.
            if sp.clean == tClean || sp.cleanNum == tClean {
                bestScore = 100
                reason = "exact"
            }

            // 2. Clue pronunciation hint match.
            if bestScore < 95 && !hintData.isEmpty {
                for (hc, hpk1, hpk2, hph) in hintData {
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
                    } else if !hpk1.isEmpty && hpk1.count >= 2 && hpk1 == sp.pk1
                        && abs(hc.count - sp.clean.count) <= max(3, hc.count / 2) {
                        if 80 > bestScore {
                            bestScore = 80
                            reason = "hint_phonetic"
                        }
                    } else if !hpk2.isEmpty && hpk2.count >= 2 && hpk2 == sp.pk2
                        && abs(hc.count - sp.clean.count) <= max(3, hc.count / 2) {
                        if 72 > bestScore {
                            bestScore = 72
                            reason = "hint_phonetic2"
                        }
                    } else if hpk1.count >= 3 && sp.pk1.count >= 3
                        && LocalCleanupPromptBuilder.levenshtein(hpk1, sp.pk1, maxDistance: 1) == 1
                        && abs(hc.count - sp.clean.count) <= 3 {
                        if 60 > bestScore {
                            bestScore = 60
                            reason = "hint_fuzzy"
                        }
                    }
                }
            }

            // 3. Exact G2P phoneme match (Niamh == Neve, Siobhan == Shavon, Colonel == kernel, SQL == sequel, C# == C sharp).
            let nSpWords = max(1, sp.raw.split(whereSeparator: \.isWhitespace).count)
            if useG2P && bestScore < 88 && tPhonemes.count >= 2 && tPhonemes == sp.phonemes {
                // Prevent 1-phoneme/tiny noise while allowing multi-word spoken forms ("C sharp" -> "C#", "P and L" -> "P&L").
                let symbolExpanded = term.contains("#") || term.contains("+") || term.contains("&")
                if nSpWords <= nTermWords + (symbolExpanded ? 2 : 1) {
                    bestScore = 88
                    reason = "g2p_exact"
                }
            }

            // 3b. Primary phonetic skeleton exact match.
            if bestScore < 85 && tPK1.count >= 2 && tPK1 == sp.pk1 {
                if abs(tPhoneticCleanLen - sp.clean.count) <= max(3, tPhoneticCleanLen / 2) {
                    bestScore = 85
                    reason = "phonetic_exact"
                }
            }

            // 3c. Vowel-preserving phonetic match for short vowel-heavy names (Leah <-> Lia).
            if bestScore < 82 && tPK1.count <= 2 && tPhoneticCleanLen >= 2 && sp.clean.count >= 2 {
                let spVPK = vowelPhoneticKey(sp.raw)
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

            // 4b. Common CLI/tech abbreviation expansion ("kube control" -> "kubectl").
            if bestScore < 75 && nSpWords == 2 && nTermWords == 1 && tClean.count >= 5 {
                let spAbbr = sp.clean
                    .replacingOccurrences(of: "control", with: "ctl")
                    .replacingOccurrences(of: "config", with: "cfg")
                    .replacingOccurrences(of: "library", with: "lib")
                if spAbbr == tClean || (LocalCleanupPromptBuilder.phoneticKey(spAbbr) == tPK1 && tPK1.count >= 3) {
                    bestScore = 78
                    reason = "abbr_exact"
                }
            }

            // 4c. Tight weighted G2P phoneme near-match (e.g. single voicing/vowel shift: Fusus <-> Fuses).
            if useG2P && bestScore < 76 && min(tPhonemes.count, sp.phonemes.count) >= 3 && (nSpWords == 1 || nTermWords > 1) {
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
            // skip weak raw-spelling consonant-skeleton fuzz so silent-letter spellings don't hijack
            // unrelated words like "Sloan" (which sounds nothing like "Shavonne").
            let allowWeakRawSpellingFuzzy = !(useG2P && !hintData.isEmpty)
            if allowWeakRawSpellingFuzzy && bestScore < 68 && sp.clean.count >= 3 && tClean.count >= 3 {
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
                    if dPK == 1 && cDist <= maxCDist {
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
                    if let termLex = LocalCleanupPhonetics.shared.lookupWord(tClean) {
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
        transcript: String,
        emailSpans: [(span: String, start: Int, end: Int)],
        existingMatches: [RawMatch],
        useG2P: Bool
    ) -> [RawMatch] {
        guard !emailSpans.isEmpty else { return [] }

        var vocabExactClean = Set<String>()
        var dictTerms: [GluedEmailDictTerm] = []
        for (term, clue) in vocabulary {
            let tc = cleanAlnum(term)
            if !tc.isEmpty { vocabExactClean.insert(tc) }
            guard !term.contains("@"),
                  !term.contains("/"),
                  !term.contains("."),
                  !term.contains(" "),
                  !term.contains("#"),
                  !term.contains("&"),
                  !term.contains("("),
                  !term.contains(")"),
                  !Self.isURLTerm(term, useG2P: useG2P) else { continue }
            guard tc.count >= 3, isASCIIAlpha(tc) else { continue }
            let hints = Set(extractPronunciationHints(from: clue).map { cleanAlnum($0) }.filter { $0.count >= 2 })
            dictTerms.append(GluedEmailDictTerm(
                term: term,
                tClean: tc,
                tPK1: LocalCleanupPromptBuilder.phoneticKey(term),
                tPK2: secondaryPhoneticKey(term),
                tPhonemes: useG2P ? LocalCleanupPhonetics.shared.phonemes(for: term) : [],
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
            // Take the token immediately preceding `@` / ` at ` so leading non-stopword prose
            // (e.g. "ask astridwebby at iCloud.com") does not block glued local-part decomposition.
            let localParts = rawLocal.split(whereSeparator: \.isWhitespace)
            guard let lastLocalSlice = localParts.last else { continue }
            let trimmedLocal = String(lastLocalSlice)
            // Only decompose a single glued pure ASCII alphabetic token (separator-delimited
            // local-parts already produce individual word spans for normal retrieval).
            guard trimmedLocal.count >= 6, trimmedLocal.count <= 36, isASCIIAlpha(trimmedLocal) else {
                continue
            }
            let localLower = trimmedLocal.lowercased()
            if vocabExactClean.contains(localLower) {
                continue
            }
            // Never split genuine single English dictionary words (e.g. "webmaster", "marketing").
            if useG2P && LocalCleanupPhonetics.shared.lookupWord(localLower) != nil {
                continue
            }

            // Compute exact UTF-16 range of the glued local-part inside `transcript`.
            let localSubRange = nsRaw.range(
                of: trimmedLocal,
                options: [.backwards],
                range: NSRange(location: 0, length: sepLoc)
            )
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
                    if let mL = matchSegment(left, allowExact: true, allowPhoneticD1: true),
                       let mR = matchSegment(right, allowExact: true, allowPhoneticD1: true),
                       mL.term.tClean != mR.term.tClean,
                       max(mL.score, mR.score) >= 85 {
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

                // Priority 1: Single-letter initial or real English word + strongly matched >=4-char dictionary term
                // (e.g. "johnwebby" -> "johnwehbe", "jwebby" -> "jwehbe").
                let leftIsWordAnchor = left.count == 1
                    || (left.count >= 3 && useG2P && LocalCleanupPhonetics.shared.lookupWord(left) != nil)
                if leftIsWordAnchor && right.count >= 4,
                   let mR = matchSegment(right, allowExact: false),
                   mR.term.tClean.count >= 4 {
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
                if rightIsWordAnchor && left.count >= 4,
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

        let tClean = cleanAlnum(stripURLSchemeAndWWW(term))
        let tHostPart = stripURLSchemeAndWWW(term).split(separator: "/").first.map(String.init) ?? stripURLSchemeAndWWW(term)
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
            let spHostBase = cleanAlnum(spHostPart.split(separator: ".").dropLast().joined(separator: ""))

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

    private static func isURLTerm(_ term: String, useG2P: Bool) -> Bool {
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

    private static func protectedEmailAndURLRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var ranges: [NSRange] = []
        for m in snapEmailRegex.matches(in: text, range: full) {
            ranges.append(m.range)
        }
        for m in snapURLRegex.matches(in: text, range: full) {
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
