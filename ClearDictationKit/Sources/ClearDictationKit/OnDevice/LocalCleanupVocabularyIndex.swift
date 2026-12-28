import Foundation
import os

/// Cached per-term phonetics that keep dictionary retrieval fast for dictionaries with thousands of terms.
///
/// The index only rules pairs out: `couldMatch` returns `false` solely when no scoring stage in
/// `LocalCleanupSpanRetriever` can fire, so scores and results are the same as scanning every pair.
enum LocalCleanupVocabularyIndex {
    struct Hint: Sendable {
        let clean: String
        let pk1: String
        let pk2: String
        let phonemes: [UInt8]
        let wordCount: Int
        let cleanSignature: Signature
        let pk1Signature: Signature
        let pk2Hash: Int
        let phonemeHash: Int
    }

    /// Length, character set and hash of a short lowercase ASCII string or phoneme sequence.
    ///
    /// One edit changes the character set by at most two members, so `setDistance > 2 * n` proves
    /// two values are more than `n` edits apart without running an edit-distance table.
    struct Signature: Sendable {
        let count: Int
        let mask: UInt64
        let hash: Int
        let first: UInt8

        init(_ text: String) {
            var mask: UInt64 = 0
            var count = 0
            var first: UInt8 = 0
            for byte in text.utf8 {
                if count == 0 { first = byte }
                count += 1
                switch byte {
                case 97...122: mask |= 1 << UInt64(byte - 97)
                case 48...57: mask |= 1 << UInt64(byte - 48 + 26)
                default: mask |= 1 << 63
                }
            }
            self.count = count
            self.mask = mask
            self.hash = text.hashValue
            self.first = first
        }

        init(phonemes: [UInt8]) {
            var mask: UInt64 = 0
            for phoneme in phonemes { mask |= 1 << UInt64(phoneme & 63) }
            self.count = phonemes.count
            self.mask = mask
            self.hash = phonemes.hashValue
            self.first = phonemes.first ?? 0
        }

        @inline(__always)
        func setDistance(to other: Signature) -> Int {
            (mask ^ other.mask).nonzeroBitCount
        }

        @inline(__always)
        func isWithin(_ edits: Int, of other: Signature) -> Bool {
            abs(count - other.count) <= edits && setDistance(to: other) <= 2 * edits
        }
    }

    struct Term: Sendable {
        let clue: String
        let clean: String
        /// Clean form with spoken symbols expanded (`"AT&T"` -> `"atandt"`); empty without symbols.
        let expandedClean: String
        let phoneticCleanLength: Int
        let pk1: String
        let pk2: String
        let vowelKey: String
        let phonemes: [UInt8]
        let lexiconPhonemes: [UInt8]?
        let hints: [Hint]
        let wordCount: Int
        let hasAcronymUppercase: Bool
        let hasSpokenSymbol: Bool
        let hasTechAbbreviation: Bool
        let isURL: Bool
        let cleanSignature: Signature
        let expandedHash: Int
        let pk1Signature: Signature
        let pk2Signature: Signature
        let vowelHash: Int
        let phonemeSignature: Signature

        init(term: String, clue: String, useG2P: Bool) {
            self.clue = clue
            clean = LocalCleanupSpanRetriever.cleanAlnum(term)
            hasSpokenSymbol = term.contains("&") || term.contains("/") || term.contains("#") || term.contains("+")
            // For symbol terms ("AT&T", "S&P 500", "P&L", "CI/CD", "C#") in G2P mode, compute spoken
            // expansions so "&" / "/" / "#" match spoken transcripts ("A T and T", "S and P 500",
            // "CI slash CD") without stripping "&" into "AT" and colliding with ordinary prepositions.
            var phoneticTerm = term
            if useG2P && hasSpokenSymbol {
                phoneticTerm = phoneticTerm
                    .replacingOccurrences(of: "++", with: " plus plus ")
                    .replacingOccurrences(of: "#", with: " sharp ")
                    .replacingOccurrences(of: "&", with: " and ")
                if !phoneticTerm.contains("://") {
                    phoneticTerm = phoneticTerm.replacingOccurrences(of: "/", with: " slash ")
                }
            }
            let phoneticClean = LocalCleanupSpanRetriever.cleanAlnum(phoneticTerm)
            expandedClean = (useG2P && hasSpokenSymbol) ? phoneticClean : ""
            phoneticCleanLength = phoneticClean.count
            pk1 = LocalCleanupPromptBuilder.phoneticKey(phoneticTerm)
            pk2 = LocalCleanupSpanRetriever.secondaryPhoneticKey(phoneticTerm)
            vowelKey = LocalCleanupSpanRetriever.vowelPhoneticKey(phoneticTerm)
            phonemes = useG2P ? LocalCleanupPhonetics.shared.phonemes(for: term) : []
            lexiconPhonemes = LocalCleanupPhonetics.shared.lookupWord(clean)
            hints = LocalCleanupSpanRetriever.extractPronunciationHints(from: clue).compactMap { raw in
                let hintClean = LocalCleanupSpanRetriever.cleanAlnum(raw)
                guard !hintClean.isEmpty else { return nil }
                let hintPK1 = LocalCleanupPromptBuilder.phoneticKey(raw)
                let hintPK2 = LocalCleanupSpanRetriever.secondaryPhoneticKey(raw)
                let hintPhonemes = useG2P ? LocalCleanupPhonetics.shared.phonemes(for: raw) : []
                return Hint(
                    clean: hintClean,
                    pk1: hintPK1,
                    pk2: hintPK2,
                    phonemes: hintPhonemes,
                    wordCount: max(1, raw.replacingOccurrences(of: "-", with: " ").split(whereSeparator: \.isWhitespace).count),
                    cleanSignature: Signature(hintClean),
                    pk1Signature: Signature(hintPK1),
                    pk2Hash: hintPK2.hashValue,
                    phonemeHash: hintPhonemes.hashValue
                )
            }
            wordCount = LocalCleanupSpanRetriever.wordCount(in: term)
            hasAcronymUppercase = term.filter(\.isUppercase).count >= 2
            hasTechAbbreviation = clean.contains("ctl") || clean.contains("cfg") || clean.contains("lib")
            isURL = !term.contains(" ") && LocalCleanupSpanRetriever.isURLTerm(term, useG2P: useG2P)
            cleanSignature = Signature(clean)
            expandedHash = expandedClean.hashValue
            pk1Signature = Signature(pk1)
            pk2Signature = Signature(pk2)
            vowelHash = vowelKey.hashValue
            phonemeSignature = Signature(phonemes: phonemes)
        }
    }

    /// Precomputed lookups for one transcript n-gram span.
    struct SpanSignature: Sendable {
        let wordCount: Int
        let isSpelledLetters: Bool
        let hasTechAbbreviationWord: Bool
        let clean: Signature
        let cleanNumberHash: Int
        let pk1: Signature
        let pk2: Signature
        let vowelHash: Int
        let phonemes: Signature
    }

    /// Returns `false` only when no retrieval stage could score this pair.
    static func couldMatch(_ term: Term, _ span: SpanSignature, useG2P: Bool) -> Bool {
        // Exact, spoken-digit, spoken-symbol and same-phoneme matches.
        let cleanHash = term.cleanSignature.hash
        if span.clean.hash == cleanHash || span.cleanNumberHash == cleanHash { return true }
        if !term.expandedClean.isEmpty,
           span.clean.hash == term.expandedHash || span.cleanNumberHash == term.expandedHash { return true }
        if useG2P, span.phonemes.hash == term.phonemeSignature.hash { return true }

        for hint in term.hints {
            if span.clean.hash == hint.cleanSignature.hash
                || span.cleanNumberHash == hint.cleanSignature.hash
                || span.pk1.hash == hint.pk1Signature.hash
                || span.pk2.hash == hint.pk2Hash
                || (useG2P && span.phonemes.hash == hint.phonemeHash) { return true }
            if hint.cleanSignature.isWithin(2, of: span.clean), hint.pk1Signature.isWithin(1, of: span.pk1) {
                return true
            }
        }

        // Four-word spans only accept the equality matches above.
        if span.wordCount >= 4 { return false }

        if span.pk1.hash == term.pk1Signature.hash || span.pk2.hash == term.pk2Signature.hash { return true }
        if term.pk1Signature.count <= 2, span.vowelHash == term.vowelHash { return true }
        if span.hasTechAbbreviationWord, term.wordCount == 1, !useG2P || term.hasTechAbbreviation { return true }

        // Spanish X <-> J swap.
        if span.wordCount == 1, term.wordCount == 1, span.clean.count == term.cleanSignature.count {
            let xj: UInt64 = (1 << 23) | (1 << 9)
            if (span.clean.mask ^ term.cleanSignature.mask) & ~xj == 0 { return true }
        }

        // Near phoneme match: at most two half-cost substitutions or one full edit.
        if useG2P, term.phonemeSignature.count >= 3, span.phonemes.count >= 3,
           span.wordCount == 1 || term.wordCount > 1 || term.lexiconPhonemes == nil,
           abs(term.phonemeSignature.count - span.phonemes.count) <= 1 {
            let distance = term.phonemeSignature.setDistance(to: span.phonemes)
            if distance <= 2 || (distance <= 4 && term.phonemeSignature.first == span.phonemes.first) { return true }
        }

        // Fuzzy spelling matches never fuse several spoken words into a one-word term.
        if span.wordCount > 1 && term.wordCount == 1 { return false }
        guard term.cleanSignature.count >= 3, span.clean.count >= 3 else { return false }
        if min(term.cleanSignature.count, span.clean.count) >= 5, term.cleanSignature.isWithin(2, of: span.clean) {
            return true
        }
        let maxLengthGap = max(3, term.cleanSignature.count / 2 + 1)
        guard abs(term.cleanSignature.count - span.clean.count) <= maxLengthGap else { return false }
        if min(term.pk1Signature.count, span.pk1.count) >= 3, term.pk1Signature.isWithin(2, of: span.pk1) { return true }
        if min(term.pk2Signature.count, span.pk2.count) >= 3, term.pk2Signature.isWithin(2, of: span.pk2) { return true }
        return false
    }

    // MARK: - Term cache

    private static let cache = OSAllocatedUnfairLock<[String: Term]>(initialState: [:])

    /// Returns analyzed terms for `vocabulary`, computing only terms that are new or whose clue changed.
    static func terms(for vocabulary: [String: String], useG2P: Bool) -> [String: Term] {
        guard useG2P else {
            return vocabulary.reduce(into: [:]) { $0[$1.key] = Term(term: $1.key, clue: $1.value, useG2P: false) }
        }
        let cached = cache.withLock { $0 }
        var resolved: [String: Term] = [:]
        resolved.reserveCapacity(vocabulary.count)
        var added = 0
        for (term, clue) in vocabulary {
            if let hit = cached[term], hit.clue == clue {
                resolved[term] = hit
            } else {
                resolved[term] = Term(term: term, clue: clue, useG2P: true)
                added += 1
            }
        }
        // Keep only the vocabulary in use, so edits, style switches and cursor terms never accumulate.
        if added > 0 || cached.count > vocabulary.count + 256 {
            let snapshot = resolved
            cache.withLock { $0 = snapshot }
        }
        return resolved
    }

    static func releaseCache() {
        cache.withLock { $0 = [:] }
    }

    // MARK: - Common words

    /// Very frequent English words. Used only to order matches when there are more than fit, so that
    /// everyday speech ("can" ~ "Cain") can't crowd out real corrections in a large dictionary.
    static let commonWords: Set<String> = Set("""
        a about above across after again against ago all almost along already also although always am among an and \
        another any anybody anyone anything anyway are area around as ask asked asking at away back bad be became \
        because become been before began being believe best better between big bit both bring but buy by call called \
        came can cannot cant case change check close come comes coming could couldnt cut day days did didnt different \
        do does doesnt doing done dont door down during each early easy eat either else end enough even evening ever \
        every everybody everyone everything example eye fact family far feel few find fine finish finished first five \
        follow for forget found four friday friend from front full gave get gets getting give given go goes going gone \
        good got great group guess guy guys had half hand happen happened hard has have havent having he head hear heard \
        help her here hers him his hold home hope hour hours house how however i idea if ill im important in inside \
        instead into is isnt issue it its itself ive job join just keep kept kind knew know known last late later least \
        leave left less let lets life like line list little live long look looked looking lot love low made make makes \
        making man many matter may maybe me mean meet meeting might mind mine minute minutes moment monday money month \
        months more morning most move moved much must my myself name near need needed needs never new next nice night no \
        nobody none nor not note nothing now number of off office often oh ok okay old on once one only open or order \
        other others our ours out over own part past pay people per perhaps person phone pick place plan play please \
        point possible probably problem put question quick quite ran rather read ready real really reason remember \
        report rest right room run said same saturday saw say saying says second see seem seems seen send sent set \
        seven several shall she should show side since sit six small so some somebody someone something sometimes soon \
        sorry sort start started stay still stop stuff such sunday sure take taken takes taking talk talked team tell \
        ten than thank thanks that thats the their them then there theres these they thing things think this those \
        though thought three through thursday time times to today together told tomorrow tonight too took top toward \
        tried try trying tuesday turn two under understand until up update upon us use used using usually very wait \
        walk want wanted wants was wasnt watch way we wednesday week weeks well went were what whatever when where \
        whether which while who whole whose why will wish with within without wont word words work worked working \
        world would wouldnt write wrong yeah year years yes yesterday yet you your yours
        """.split(separator: " ").map(String.init))

    // MARK: - Relevant subset for inline vocabularies

    /// Longest full dictionary sent inline to a cloud model. Larger dictionaries send the most
    /// relevant entries instead, so prompt size, cost and latency stay bounded for any dictionary.
    static let maxInlineCharacters = 12_000

    static func fitsInline(_ vocabulary: [String: String]) -> Bool {
        var total = 0
        for (term, clue) in vocabulary {
            total += term.utf8.count + clue.utf8.count + 6
            if total > maxInlineCharacters { return false }
        }
        return true
    }

    /// Entries that sound or look like something in `transcript`, best first, within the inline limit.
    /// Compares letters and sound skeletons rather than English pronunciations, so it also works for Spanish.
    static func relevantEntries(in vocabulary: [String: String], transcript: String) -> [String: String] {
        let words = LocalCleanupSpanRetriever.asciiWords(in: transcript)
        guard !words.isEmpty else { return [:] }
        struct Span {
            let clean: String
            let pk1: String
            let cleanSignature: Signature
            let pk1Signature: Signature
            let pk2: String
        }
        var seen = Set<String>()
        var spans: [Span] = []
        for start in words.indices {
            for width in 1...3 where start + width <= words.count {
                let clean = words[start..<(start + width)].joined()
                guard clean.utf8.count >= 2, seen.insert(clean).inserted else { continue }
                let pk1 = LocalCleanupPromptBuilder.phoneticKey(clean)
                spans.append(Span(
                    clean: clean,
                    pk1: pk1,
                    cleanSignature: Signature(clean),
                    pk1Signature: Signature(pk1),
                    pk2: LocalCleanupSpanRetriever.secondaryPhoneticKey(clean)
                ))
            }
        }
        let longWords = Set(words.filter { $0.utf8.count >= 4 && !commonWords.contains($0) })

        var ranked: [(score: Int, term: String, clue: String)] = []
        for (name, term) in terms(for: vocabulary, useG2P: true) {
            var score = 0
            for span in spans {
                if span.clean == term.clean || term.hints.contains(where: { $0.clean == span.clean }) {
                    score = 100
                    break
                }
                let isCommon = commonWords.contains(span.clean)
                if term.pk1.utf8.count >= 2, span.pk1 == term.pk1 {
                    score = max(score, isCommon ? 45 : 85)
                } else if term.pk2.utf8.count >= 2, span.pk2 == term.pk2 {
                    score = max(score, isCommon ? 40 : 75)
                } else if !isCommon, min(span.cleanSignature.count, term.cleanSignature.count) >= 4 {
                    if score < 65, span.cleanSignature.isWithin(2, of: term.cleanSignature),
                       LocalCleanupPromptBuilder.levenshtein(span.clean, term.clean, maxDistance: 2) <= 2 {
                        score = 65
                    } else if score < 55, min(span.pk1Signature.count, term.pk1Signature.count) >= 3,
                              span.pk1Signature.isWithin(1, of: term.pk1Signature),
                              LocalCleanupPromptBuilder.levenshtein(span.pk1, term.pk1, maxDistance: 1) <= 1 {
                        score = 55
                    }
                }
            }
            // Emails, URLs and multi-word names: any distinctive spoken part counts.
            if score < 60, term.wordCount > 1 || term.isURL || name.contains("@"),
               longWords.contains(where: { term.clean.contains($0) }) {
                score = 60
            }
            if score > 0 { ranked.append((score, name, term.clue)) }
        }
        ranked.sort { ($1.score, $0.term) < ($0.score, $1.term) }

        var result: [String: String] = [:]
        var used = 0
        for entry in ranked {
            let size = entry.term.utf8.count + entry.clue.utf8.count + 6
            guard used + size <= maxInlineCharacters else { continue }
            result[entry.term] = entry.clue
            used += size
        }
        return result
    }

    // MARK: - Speech recognition hints

    static let maxSpeechHints = 100

    /// Picks the speech-recognition hints for `vocabulary`. Everything is sent when it fits. Otherwise
    /// terms this person recently dictated go first, then terms with a "sounds like" hint, then words a
    /// recognizer is least likely to know. Ties are spread across the dictionary, not taken from A.
    static func speechHints(for vocabulary: [String: String], recentTexts: () -> [String]) -> [String] {
        let usable = vocabulary.keys
            .map { (key: $0, trimmed: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0.trimmed.count >= 2 && $0.trimmed.count <= 64 }
            .sorted { $0.trimmed < $1.trimmed }
        guard usable.count > maxSpeechHints else { return usable.map(\.trimmed) }

        var recent = Set<String>()
        for text in recentTexts() {
            let words = LocalCleanupSpanRetriever.asciiWords(in: text)
            for start in words.indices {
                for width in 1...4 where start + width <= words.count {
                    recent.insert(words[start..<(start + width)].joined())
                }
            }
        }
        // Runs as recording starts, so it does only cheap lookups instead of the full term analysis.
        var tiers: [[String]] = [[], [], [], []]
        for entry in usable {
            let clean = LocalCleanupSpanRetriever.cleanAlnum(entry.key)
            if !clean.isEmpty, recent.contains(clean), !commonWords.contains(clean) {
                tiers[0].append(entry.trimmed)
            } else if !LocalCleanupSpanRetriever.extractPronunciationHints(from: vocabulary[entry.key] ?? "").isEmpty {
                tiers[1].append(entry.trimmed)
            } else if LocalCleanupPhonetics.shared.lookupWord(clean) == nil {
                tiers[2].append(entry.trimmed)
            } else {
                tiers[3].append(entry.trimmed)
            }
        }
        var picked: [String] = []
        for tier in tiers {
            let room = maxSpeechHints - picked.count
            guard room > 0 else { break }
            if tier.count <= room {
                picked += tier
            } else {
                picked += (0..<room).map { tier[$0 * tier.count / room] }
            }
        }
        return picked
    }
}
