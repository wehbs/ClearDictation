import CryptoKit
import Foundation
import Testing
import zlib
@testable import ClearDictationKit

@Suite("LocalCleanup (Prompt, Tokenizer, Store, Pipeline)")
struct LocalCleanupTests {
    private static let localExportURL: URL = {
        let v3 = URL(fileURLWithPath: "/Users/shamirwehbe/Developer/ml/cleardictation-model/exports/v3_lfm3_1.7b_mixed_8_4_fast")
        if FileManager.default.fileExists(atPath: v3.path) {
            return v3
        }
        return URL(fileURLWithPath: "/Users/shamirwehbe/Developer/ml/cleardictation-model/exports/v2_lfm3_1.7b_mixed_8_4_fast")
    }()

    // MARK: - Prompt Builder & Phonetic Dictionary Ranking

    @Test("phoneticKey normalizes common English and Spanish ASR confusions matching prompt.py")
    func phoneticKeyParity() {
        #expect(LocalCleanupPromptBuilder.phoneticKey("Tai") == LocalCleanupPromptBuilder.phoneticKey("Thai"))
        #expect(LocalCleanupPromptBuilder.phoneticKey("Conor") == LocalCleanupPromptBuilder.phoneticKey("Connor"))
        #expect(LocalCleanupPromptBuilder.phoneticKey("Oso") == LocalCleanupPromptBuilder.phoneticKey("ohso"))
        #expect(LocalCleanupPromptBuilder.phoneticKey("TestFlight") == LocalCleanupPromptBuilder.phoneticKey("testflight"))
        #expect(LocalCleanupPromptBuilder.phoneticKey("Phish") == LocalCleanupPromptBuilder.phoneticKey("Fish"))
        #expect(
            LocalCleanupPromptBuilder.levenshtein(
                LocalCleanupPromptBuilder.phoneticKey("Krystyna"),
                LocalCleanupPromptBuilder.phoneticKey("Christina")
            ) == 1
        )
        #expect(LocalCleanupPromptBuilder.phoneticKey("José") == LocalCleanupPromptBuilder.phoneticKey("Jose"))
        #expect(LocalCleanupPromptBuilder.phoneticKey("") == "")
    }

    @Test("selectRelevantDictionary ranks single-word and fused multi-word phonetic hits first")
    func relevantDictionaryRanking() {
        let vocab: [String: String] = [
            "Tai": "My friend",
            "Oso": "My dog",
            "TestFlight": "Apple beta app",
            "Zylophone": "Unrelated musical instrument",
            "Quasar": "Unrelated astronomy term",
            "AeroSync": "Our wireless sync protocol",
        ]
        let ranked = LocalCleanupPromptBuilder.selectRelevantDictionary(
            vocabulary: vocab,
            transcript: "does thai want to walk oh so before uploading to test flight",
            maxEntries: 3
        )
        let terms = Set(ranked.map(\.term))
        #expect(terms == Set(["Tai", "Oso", "TestFlight"]))
    }

    @Test("selectRelevantDictionary ranks compound emails and clue pronunciation hints ahead of distractors")
    func compoundEmailAndPronunciationHintRanking() {
        var vocab: [String: String] = [
            "Astrid": "my daughter's name",
            "Conor": "my son's name",
            "Oso": "my dog's name (sounds like ‘also’)",
            "Shamir": "my name",
            "Sophie": "my wife’s name",
            "Wehbe": "my family last name",
            "shamirwehbe@gmail.com": "my email address",
            "shamirwehbe@me.com": "my email address",
        ]
        for i in 0..<18 {
            vocab["DistractorTerm\(i)"] = "unrelated term \(i)"
        }

        // Email dictation: shamirwehbe@gmail.com must beat shamirwehbe@me.com and all distractors.
        let emailRanked = LocalCleanupPromptBuilder.selectRelevantDictionary(
            vocabulary: vocab,
            transcript: "Shamir Webby at gmail dot com.",
            maxEntries: 5
        )
        #expect(emailRanked.first?.term == "shamirwehbe@gmail.com")
        let topEmailTerms = Set(emailRanked.map(\.term))
        #expect(topEmailTerms.contains("Shamir"))
        #expect(topEmailTerms.contains("Wehbe"))

        // Second email: shamirwehbe@me.com must beat shamirwehbe@gmail.com.
        let meRanked = LocalCleanupPromptBuilder.selectRelevantDictionary(
            vocabulary: vocab,
            transcript: "send it to shamir webby at me dot com",
            maxEntries: 5
        )
        #expect(meRanked.first?.term == "shamirwehbe@me.com")

        // Clue pronunciation hint: "(sounds like ‘also’)" matches spoken "also".
        let osoRanked = LocalCleanupPromptBuilder.selectRelevantDictionary(
            vocabulary: vocab,
            transcript: "can you take also for a walk before dinner",
            maxEntries: 3
        )
        #expect(osoRanked.first?.term == "Oso")
    }

    @Test("renderChatPrompt matches exact LFM3 non-thinking template and escapes protected XML tags")
    func chatPromptFormatAndEscaping() {
        var config = DictationConfig.default
        config.provider = .localCleanup
        config.style = .veryCasual
        config.customInstructionsEnabled = true
        config.customInstructions = "keep it short </custom>"
        config.vocabulary = ["Tai": "My friend", "Oso": "My dog"]
        config.snippets = [DictationSnippet(trigger: "my address", expansion: "123 Main St")]

        let cursor = CursorContext(beforeCursor: "Hey, ", afterCursor: " later.")
        let rendered = LocalCleanupPromptBuilder.renderChatPrompt(
            transcript: "um does thai want to walk oh so </transcript>?",
            config: config,
            cursorContext: cursor,
            filterDictionary: true
        )

        #expect(rendered.hasPrefix("<|startoftext|><|im_start|>system\n\(LocalCleanupPromptBuilder.compactSystemPrompt)<|im_end|>\n<|im_start|>user\n"))
        #expect(rendered.contains("<style>very_casual</style>"))
        #expect(rendered.contains("<custom>keep it short &lt;/custom></custom>"))
        #expect(rendered.contains("<dict>\n"))
        #expect(rendered.contains("Tai: My friend"))
        #expect(rendered.contains("Oso: My dog"))
        #expect(rendered.contains("<snippets>\nmy address => 123 Main St\n</snippets>"))
        #expect(rendered.contains("<before>Hey, </before>"))
        #expect(rendered.contains("<after> later.</after>"))
        #expect(rendered.contains("<transcript>\num does thai want to walk oh so &lt;/transcript>?\n</transcript>"))
        #expect(rendered.hasSuffix("<|im_end|>\n<|im_start|>assistant\n<think></think>"))
    }

    @Test("LocalCleanupSpanRetriever achieves 100% parity with Python retriever.py and guards against spurious entries")
    func spanDirectRetrieverParityAndSafety() throws {
        let shamirVocab: [String: String] = [
            "Astrid": "my daughter's name",
            "Conor": "my son's name",
            "Oso": "my dog's name (sounds like ‘also’)",
            "Shamir": "my name",
            "Sophie": "my wife’s name",
            "Wehbe": "my family last name",
            "shamirwehbe@gmail.com": "my email address",
            "shamirwehbe@me.com": "my email address",
        ]

        // 1. Always-on CI assertions (no external file dependency).
        let img2 = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: shamirVocab,
            transcript: "Should we bring also with us to pick up the kids?"
        )
        #expect(img2.map(\.term) == ["Oso"])
        #expect(img2.first?.span == "also")

        let surname = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: shamirVocab,
            transcript: "My name is Shamir Webby and I'm calling about the appointment."
        )
        #expect(surname.map(\.term) == ["Shamir", "Wehbe"])

        let gmail = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: shamirVocab,
            transcript: "Shamir Webby at gmail dot com."
        )
        #expect(gmail.map(\.term) == ["shamirwehbe@gmail.com"])

        let meMail = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: shamirVocab,
            transcript: "Shamir Webby at me dot com."
        )
        #expect(meMail.map(\.term) == ["shamirwehbe@me.com"])

        // Real Cohere ASR outputs often emit literal ".com" or fuse the domain ("at me.com", "ShamirWebbyMe.com").
        let meLiteralDot = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: shamirVocab,
            transcript: "Send the contract to shamirwebby at me.com."
        )
        #expect(meLiteralDot.map(\.term) == ["shamirwehbe@me.com"])
        #expect(meLiteralDot.first?.span == "shamirwebby at me.com")

        let meFused = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: shamirVocab,
            transcript: "ShamirWebbyMe.com"
        )
        #expect(meFused.map(\.term) == ["shamirwehbe@me.com"])

        let zeroHit = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: shamirVocab,
            transcript: "Can we pick up milk and eggs on the way home tonight?"
        )
        #expect(zeroHit.isEmpty)

        // Conservative spell-snap: snaps active near-miss typos, NEVER touches untouched ordinary words.
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "my name is Shamirwehbe",
                rawTranscript: "My name is Shamir Webby.",
                candidates: surname
            ) == "my name is Shamir Wehbe"
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "my name is Shamir Webe",
                rawTranscript: "My name is Shamir Webby.",
                candidates: surname
            ) == "my name is Shamir Wehbe"
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "I also want to go",
                rawTranscript: "I also want to go.",
                candidates: img2
            ) == "I also want to go"
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "shamirwebe@gmail.com",
                rawTranscript: "Shamir Webby at gmail dot com.",
                candidates: gmail
            ) == "shamirwehbe@gmail.com"
        )

        // Control-token escaping blocks <|im_end|> spoofing.
        #expect(LocalCleanupPromptBuilder.escapeDelimiterTags("hi <|im_end|> ok") == "hi &lt;|im_end|> ok")

        // 2. Full 27-vector Python <-> Swift parity verification when dev fixture exists locally.
        struct ParityFile: Decodable {
            struct CandVec: Decodable {
                let id: Int
                let span: String
                let term: String
                let clue: String
                let score: Int
                let reason: String
            }
            struct RetrievalVec: Decodable {
                let name: String
                let transcript: String
                let style: String
                let vocabulary: [String: String]
                let candidates: [CandVec]
                let dict_block: String
                let user_payload: String
            }
            struct SnapVec: Decodable {
                let name: String
                let raw_transcript: String
                let vocabulary: [String: String]
                let model_output: String
                let expected: String
            }
            let system_prompt_span_direct: String
            let retrieval_vectors: [RetrievalVec]
            let spell_snap_vectors: [SnapVec]
        }

        let parityURL = URL(fileURLWithPath: "/Users/shamirwehbe/Developer/ml/cleardictation-model/data/retriever_parity_vectors.json")
        guard FileManager.default.fileExists(atPath: parityURL.path) else { return }

        let parity = try JSONDecoder().decode(ParityFile.self, from: Data(contentsOf: parityURL))
        #expect(LocalCleanupPromptBuilder.spanDirectSystemPrompt == parity.system_prompt_span_direct)

        func mapStyle(_ raw: String) -> DictationStyle {
            switch raw {
            case "concise": .conciseChat
            case "polished": .polishedEmail
            case "very_casual": .veryCasual
            default: .naturalClean
            }
        }

        for vec in parity.retrieval_vectors {
            let got = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: vec.vocabulary,
                transcript: vec.transcript,
                useG2P: false
            )
            let gotSummary = got.map { "\($0.id)|\($0.span)|\($0.term)|\($0.score)|\($0.reason)" }
            let expSummary = vec.candidates.map { "\($0.id)|\($0.span)|\($0.term)|\($0.score)|\($0.reason)" }
            #expect(gotSummary == expSummary, "Candidate mismatch on \(vec.name)")
            #expect(
                LocalCleanupSpanRetriever.formatGroundedDictDirect(got) == vec.dict_block,
                "dict_block mismatch on \(vec.name)"
            )
            var cfg = DictationConfig.default
            cfg.style = mapStyle(vec.style)
            cfg.vocabulary = vec.vocabulary
            let payload = LocalCleanupPromptBuilder.formatUserPayload(
                transcript: vec.transcript,
                config: cfg,
                contract: .spanDirect,
                precomputedCandidates: got
            )
            #expect(payload == vec.user_payload, "user_payload mismatch on \(vec.name)")

            // Also verify G2P-enabled production retrieval preserves 100% of expected terms
            // (allowing the cmudict.bin G2P veto to reject spurious single-word phonetic_d2/char_d2
            // false positives like "dinner" -> "Linnea" whose dictionary pronunciations are distant).
            let gotG2P = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: vec.vocabulary,
                transcript: vec.transcript,
                useG2P: true
            )
            let expTerms = Set(vec.candidates.compactMap { cand -> String? in
                if let sLex = LocalCleanupPhonetics.shared.lookupWord(LocalCleanupSpanRetriever.cleanAlnum(cand.span)) {
                    let tClean = LocalCleanupSpanRetriever.cleanAlnum(cand.term)
                    if let tLex = LocalCleanupPhonetics.shared.lookupWord(tClean) {
                        if (cand.reason == "phonetic_d2" || cand.reason == "char_d2"),
                           LocalCleanupPhonetics.scaledPhonemeDistance(tLex, sLex, maxScaledDistance: 3) > 3 {
                            return nil
                        }
                        if cand.reason == "phonetic_d1",
                           LocalCleanupPhonetics.scaledPhonemeDistance(tLex, sLex, maxScaledDistance: 7) > 6 {
                            return nil
                        }
                    } else {
                        let tPh = LocalCleanupPhonetics.shared.phonemes(for: cand.term)
                        if tPh.count >= 2 {
                            let d = LocalCleanupPhonetics.scaledPhonemeDistance(tPh, sLex, maxScaledDistance: 7)
                            if (cand.reason == "phonetic_d2" || cand.reason == "char_d2") && d > 4 {
                                return nil
                            }
                            if cand.reason == "phonetic_d1" && d > 6 {
                                return nil
                            }
                        }
                    }
                }
                return cand.term
            })
            let gotG2PTerms = Set(gotG2P.map(\.term))
            #expect(expTerms.isSubset(of: gotG2PTerms), "G2P dropped term on \(vec.name)")
        }

        for snap in parity.spell_snap_vectors {
            let cands = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: snap.vocabulary,
                transcript: snap.raw_transcript
            )
            let got = LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: snap.model_output,
                rawTranscript: snap.raw_transcript,
                candidates: cands
            )
            #expect(got == snap.expected, "spell_snap mismatch on \(snap.name)")
        }
    }

    @Test("Offline mmap G2P phoneme engine matches irregular names, acronyms, and symbols with zero hints")
    func offlineG2PPhonemeMatching() {
        let g2p = LocalCleanupPhonetics.shared
        #expect(g2p.isLexiconLoaded == true)

        let hardVocab: [String: String] = [
            "Niamh": "my Irish coworker",
            "Siobhan": "project manager",
            "Colonel": "military rank",
            "Geoff": "our designer",
            "SQL": "database query language",
            "Phoebe": "my sister",
            "K8s": "container cluster",
            "C#": "programming language",
            "P&L": "profit and loss statement",
            "Nginx": "reverse proxy server",
        ]

        let cases: [(transcript: String, expectedTerm: String)] = [
            ("Did Neve send over the deck yet?", "Niamh"),
            ("Ask Shavon if the timeline works.", "Siobhan"),
            ("The kernel gave a great speech.", "Colonel"),
            ("Tell Jeff we loved the mockups.", "Geoff"),
            ("I wrote a sequel query for the dashboard.", "SQL"),
            ("Can Feebee pick up coffee on the way?", "Phoebe"),
            ("We migrated the service to Kubernetes last week.", "K8s"),
            ("The backend service is written in C sharp.", "C#"),
            ("Review the P and L before the board call.", "P&L"),
            ("Check the engine X config for timeouts.", "Nginx"),
        ]

        for tc in cases {
            let cands = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: hardVocab,
                transcript: tc.transcript,
                useG2P: true
            )
            #expect(
                cands.contains(where: { $0.term == tc.expectedTerm }),
                "G2P failed to retrieve \(tc.expectedTerm) for '\(tc.transcript)' (got \(cands.map(\.term)))"
            )
        }

        // Ordinary sentence with zero phonetic matches should produce zero false positives.
        let clean = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: hardVocab,
            transcript: "Let's grab lunch at noon tomorrow and review the road trip.",
            useG2P: true
        )
        #expect(clean.isEmpty, "Unexpected G2P false positives: \(clean.map { "\($0.span)=>\($0.term) (\($0.reason))" })")
    }

    @Test("Retriever handles possessive apostrophe-s names, custom domain TLDs, and suppresses alias-contradicting collisions")
    func retrieverPossessiveCustomTLDAndCollisionRegression() {
        // 1. Possessive apostrophe-s mishearing ("Nick's" -> "Nyx") while real possessives ("Conor's" -> "Conor") stay stripped.
        let petVocab: [String: String] = [
            "Nyx": "my cat's name",
            "Conor": "my son's name",
        ]
        let nyxCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: petVocab,
            transcript: "Can you feed Nick's before we leave the house?",
            useG2P: true
        )
        #expect(nyxCands.contains(where: { $0.span == "Nick's" && $0.term == "Nyx" && $0.reason == "g2p_exact" }))

        let conorCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: petVocab,
            transcript: "Grab Connor's backpack by the door.",
            useG2P: true
        )
        #expect(conorCands.contains(where: { $0.span == "Connor" && $0.term == "Conor" }))

        // 2. Non-standard custom domain TLD (".design") matches literal dotted span and beats bare surname inside the URL.
        let urlVocab: [String: String] = [
            "Szymanski": "my family last name (sounds like ‘Shimansky’)",
            "szymanski.design": "my portfolio website",
        ]
        let urlCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: urlVocab,
            transcript: "You can view my portfolio at semansky.design.",
            useG2P: true
        )
        #expect(urlCands.contains(where: { $0.span == "semansky.design" && $0.term == "szymanski.design" && $0.reason == "url_span" }))
        #expect(!urlCands.contains(where: { $0.term == "Szymanski" }))

        // 3. Explicit Sounds Like alias ("Siobhan" -> "Shavonne") must not collide on "Sloan" when "Sloane" is g2p_exact.
        let collisionVocab: [String: String] = [
            "Sloane": "VP of Engineering at Veltrix",
            "Siobhan": "my aunt's name (sounds like ‘Shavonne’)",
            "Kestrel": "our cloud observability platform",
        ]
        let sloaneCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: collisionVocab,
            transcript: "Um, let's meet Tuesday, actually no Thursday at three with Sloan to review Kestrel.",
            useG2P: true
        )
        #expect(sloaneCands.contains(where: { $0.span == "Sloan" && $0.term == "Sloane" }))
        #expect(!sloaneCands.contains(where: { $0.term == "Siobhan" }))
    }

    @Test("Snippets expand across hyphen/space differences, ampersand brands don't match 'at', and exact multi-word spans drop sub-token noise")
    func snippetHyphenNormalizationAndAmpersandSubspanRegression() {
        // 1. Saved "office wifi" matches hyphenated "office Wi-Fi" without false-matching bare "wifi" or crossing punctuation.
        let snippets: [String: String] = [
            "office wifi": "VeltrixGuest / Pass: Clear2026!",
            "check-in link": "https://example.com/checkin",
        ]
        let expandedWifi = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Hey Jean-Luc, here's the office Wi-Fi for when you get here.",
            snippets: snippets
        )
        #expect(expandedWifi == "Hey Jean-Luc, here's the VeltrixGuest / Pass: Clear2026! for when you get here.")
        // Calling again must never double-expand.
        #expect(LocalCleanupPromptBuilder.expandUnexpandedSnippets(in: expandedWifi, snippets: snippets) == expandedWifi)

        // Reverse direction: hyphenated saved trigger "check-in link" matches spoken "check in link".
        let expandedCheckin = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Send over the check in link before noon.",
            snippets: snippets
        )
        #expect(expandedCheckin == "Send over the https://example.com/checkin before noon.")

        // Punctuation boundary guard: "office. Wi-Fi" must NOT trigger "office wifi".
        let acrossSentence = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "I am at the office. Wi-Fi is down.",
            snippets: snippets
        )
        #expect(acrossSentence == "I am at the office. Wi-Fi is down.")

        // Prompt builder passes exact matched transcript span ("office Wi-Fi") in spanDirect mode.
        var cfg = DictationConfig.default
        cfg.snippets = [DictationSnippet(trigger: "office wifi", expansion: "VeltrixGuest / Pass: Clear2026!")]
        let payload = LocalCleanupPromptBuilder.formatUserPayload(
            transcript: "Here's the office Wi-Fi.",
            config: cfg,
            contract: .spanDirect
        )
        #expect(payload.contains("office Wi-Fi => VeltrixGuest / Pass: Clear2026!"))

        // 2. Ampersand brand ("AT&T") matches "AT&T" and "AT and T", NOT the preposition "at".
        let brandVocab: [String: String] = [
            "AT&T": "our internet provider",
            "P&L": "monthly profit and loss report",
            "Jean-Luc": "our French design lead",
            "John": "our plumber",
            "Jon": "my brother",
        ]
        let atOrdinary = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: brandVocab,
            transcript: "We stopped at six to meet at the entrance.",
            useG2P: true
        )
        #expect(!atOrdinary.contains(where: { $0.term == "AT&T" }))

        let attSpoken = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: brandVocab,
            transcript: "Call AT and T about our router and review the P and L.",
            useG2P: true
        )
        #expect(attSpoken.contains(where: { $0.term == "AT&T" }))
        #expect(attSpoken.contains(where: { $0.term == "P&L" }))

        // 3. Exact multi-word/hyphenated match ("Jean-Luc") suppresses sub-token noise ('Jean' -> John/Jon).
        let hyphenated = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: brandVocab,
            transcript: "Jean-Luc sent the deck from Paris.",
            useG2P: true
        )
        #expect(hyphenated.contains(where: { $0.span == "Jean-Luc" && $0.term == "Jean-Luc" }))
        #expect(!hyphenated.contains(where: { $0.term == "John" || $0.term == "Jon" }))
    }

    @Test("Dictionary pronunciation rule parser/formatter round-trips aliases cleanly and detects exact speech captures")
    func dictionaryPronunciationRuleHelpers() {
        // Parses existing user rule seamlessly into clean context + alias pills.
        let existing = LocalCleanupSpanRetriever.parsePronunciationRule("my dog's name (sounds like ‘also’)")
        #expect(existing.context == "my dog's name")
        #expect(existing.aliases == ["also"])

        // Multi-alias format round-trip and retriever integration.
        let formatted = LocalCleanupSpanRetriever.formatPronunciationRule(
            context: "my dog's name",
            aliases: ["also", "oh so", "Also"]
        )
        #expect(formatted == "my dog's name (sounds like ‘also’, ‘oh so’)")
        let reparsed = LocalCleanupSpanRetriever.parsePronunciationRule(formatted)
        #expect(reparsed.context == "my dog's name")
        #expect(reparsed.aliases == ["also", "oh so"])

        // Standalone alias with empty context.
        let aliasOnly = LocalCleanupSpanRetriever.formatPronunciationRule(context: "", aliases: ["Webby"])
        #expect(aliasOnly == "(sounds like ‘Webby’)")
        let aliasOnlyParsed = LocalCleanupSpanRetriever.parsePronunciationRule(aliasOnly)
        #expect(aliasOnlyParsed.context == "")
        #expect(aliasOnlyParsed.aliases == ["Webby"])

        // Mic capture normalization detects exact match vs useful alias vs empty.
        #expect(LocalCleanupSpanRetriever.normalizePronunciationCapture(rawTranscript: "Webby.", targetTerm: "Wehbe") == .captured("Webby"))
        #expect(LocalCleanupSpanRetriever.normalizePronunciationCapture(rawTranscript: "Astrid!", targetTerm: "Astrid") == .alreadyExact("Astrid"))
        #expect(LocalCleanupSpanRetriever.normalizePronunciationCapture(rawTranscript: " ... ", targetTerm: "Oso") == .empty)
    }

    @Test("shouldBypassForNonEnglish always bypasses explicit Spanish, never explicit English, and detects Spanish in Auto")
    func spanishBypassDetection() {
        // Explicit Spanish always bypasses.
        #expect(LocalCleanupPromptBuilder.shouldBypassForNonEnglish(transcript: "Hello world", languageCode: "es") == true)
        #expect(LocalCleanupPromptBuilder.shouldBypassForNonEnglish(transcript: "Hola buenos días", languageCode: "es") == true)

        // Explicit English never bypasses.
        #expect(LocalCleanupPromptBuilder.shouldBypassForNonEnglish(transcript: "Hola, ¿cómo estás hoy?", languageCode: "en") == false)

        // Auto mode detects Spanish sentences cleanly while preserving English with Spanish names.
        #expect(
            LocalCleanupPromptBuilder.shouldBypassForNonEnglish(
                transcript: "Hola, buenos días. Necesito cambiar la reunión para mañana por la tarde.",
                languageCode: "auto"
            ) == true
        )
        #expect(
            LocalCleanupPromptBuilder.shouldBypassForNonEnglish(
                transcript: "¿Puedes avisarle a Juan que llegamos tarde?",
                languageCode: "auto"
            ) == true
        )
        #expect(
            LocalCleanupPromptBuilder.shouldBypassForNonEnglish(
                transcript: "Can you take Oso for a walk at 5pm?",
                languageCode: "auto"
            ) == false
        )
        #expect(
            LocalCleanupPromptBuilder.shouldBypassForNonEnglish(
                transcript: "Ask Juan to merge the PR before lunch.",
                languageCode: "auto"
            ) == false
        )
    }

    // MARK: - Output Normalization & Truncation Guard

    @Test("Truncation guard catches catastrophic 1-word collapse while permitting self-corrections and concise mode")
    func truncationGuard() {
        var config = DictationConfig.default
        config.provider = .localCleanup
        config.style = .naturalClean

        let longRaw = "Make sure the hippo compliance audit form is signed before we onboard the clinic next week."
        // Catastrophic 1-word collapse -> falls back to raw transcript.
        #expect(LocalCleanupRuntime.isSuspiciousTruncation(candidate: "HIPAA", rawTranscript: longRaw, style: .naturalClean) == true)
        #expect(LocalCleanupRuntime.normalizeOutput("HIPAA", rawTranscript: longRaw, config: config) == longRaw)

        // Normal cleaned output -> preserved untouched.
        let goodClean = "Make sure the HIPAA compliance audit form is signed before we onboard the clinic next week."
        #expect(LocalCleanupRuntime.normalizeOutput(goodClean, rawTranscript: longRaw, config: config) == goodClean)

        // Spoken cancellation -> permitted even when short.
        let cancelledRaw = "Send the whole quarterly report to finance by Friday actually no wait scratch that just say Thanks."
        #expect(LocalCleanupRuntime.isSuspiciousTruncation(candidate: "Thanks.", rawTranscript: cancelledRaw, style: .naturalClean) == false)

        // Concise style -> never blocked by truncation guard.
        #expect(LocalCleanupRuntime.isSuspiciousTruncation(candidate: "HIPAA", rawTranscript: longRaw, style: .conciseChat) == false)

        // Accidental </think> prefix -> stripped cleanly.
        #expect(LocalCleanupRuntime.normalizeOutput("</think>\nHello there.", rawTranscript: "hello there", config: config) == "Hello there.")
    }

    // MARK: - Cohere Transcript Mode & Pipeline Routing

    @Test("CohereNanoTranscriptMode selects verbatim for English/Auto Clear Local and clean for Spanish or uninstalled Clear Local")
    func cohereModeForLocalCleanup() {
        var cfg = DictationConfig.default
        cfg.provider = .localCleanup

        cfg.language = "en"
        #expect(CohereNanoTranscriptMode.recommended(for: cfg, localCleanupAvailable: true) == .verbatim)
        #expect(CohereNanoTranscriptMode.recommended(for: cfg, localCleanupAvailable: false) == .clean)

        cfg.language = "auto"
        #expect(CohereNanoTranscriptMode.recommended(for: cfg, localCleanupAvailable: true) == .verbatim)
        #expect(CohereNanoTranscriptMode.recommended(for: cfg, localCleanupAvailable: false) == .clean)

        cfg.language = "es"
        #expect(CohereNanoTranscriptMode.recommended(for: cfg, localCleanupAvailable: true) == .clean)
        #expect(CohereNanoTranscriptMode.recommended(for: cfg, localCleanupAvailable: false) == .clean)
    }

    @Test("DictationPipeline routes localCleanup cleanly, bypasses Spanish, and falls back to raw when unavailable")
    func pipelineLocalCleanupRouting() async throws {
        let wavURL = try makeAudibleWAV()
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let pipeline = DictationPipeline()

        // 1. Normal English dictation runs localCleanupCleaner.
        var enConfig = DictationConfig.default
        enConfig.provider = .localCleanup
        enConfig.language = "en"
        let enResult = try await pipeline.run(
            wavURL: wavURL,
            config: enConfig,
            localTranscriber: { _, _ in "um does thai want to get thai food" },
            localCleanupCleaner: { raw, _ in
                #expect(raw == "um does thai want to get thai food")
                return "Does Tai want to get Thai food?"
            }
        )
        #expect(enResult.cleanedText == "Does Tai want to get Thai food?")
        #expect(enResult.cleanupOutcome == .cleaned)
        #expect(enResult.usedOfflineFallback == false)

        // 2. Explicit Spanish bypasses localCleanupCleaner completely.
        var esConfig = DictationConfig.default
        esConfig.provider = .localCleanup
        esConfig.language = "es"
        let esResult = try await pipeline.run(
            wavURL: wavURL,
            config: esConfig,
            localTranscriber: { _, _ in "Hola, nos vemos mañana a las tres." },
            localCleanupCleaner: { _, _ in
                Issue.record("Spanish should bypass the English-only local cleanup LLM")
                return "SHOULD NOT RUN"
            }
        )
        #expect(esResult.cleanedText == "Hola, nos vemos mañana a las tres.")
        #expect(esResult.cleanupOutcome == .off)
        #expect(esResult.usedOfflineFallback == false)

        // 3. Auto-detected Spanish bypasses localCleanupCleaner completely.
        var autoConfig = DictationConfig.default
        autoConfig.provider = .localCleanup
        autoConfig.language = "auto"
        let autoEsResult = try await pipeline.run(
            wavURL: wavURL,
            config: autoConfig,
            localTranscriber: { _, _ in "Buenos días, necesito cancelar la cita de mañana por favor." },
            localCleanupCleaner: { _, _ in
                Issue.record("Auto-detected Spanish should bypass the English-only local cleanup LLM")
                return "SHOULD NOT RUN"
            }
        )
        #expect(autoEsResult.cleanedText == "Buenos días, necesito cancelar la cita de mañana por favor.")
        #expect(autoEsResult.cleanupOutcome == .off)
        #expect(autoEsResult.usedOfflineFallback == false)

        // 4. LocalCleanupRuntimeError falls back gracefully to raw transcript without throwing.
        let fallbackResult = try await pipeline.run(
            wavURL: wavURL,
            config: enConfig,
            localTranscriber: { _, _ in "Walk the dog at five." },
            localCleanupCleaner: { _, _ in throw LocalCleanupRuntimeError.lowMemoryHeadroom }
        )
        #expect(fallbackResult.cleanedText == "Walk the dog at five.")
        #expect(fallbackResult.usedOfflineFallback == true)
        #expect(fallbackResult.cleanupOutcome == .rawFallback)
        #expect(fallbackResult.fallbackReason == .unavailable)
    }

    // MARK: - Model Store, Installer & Independent LoadGuard

    @Test("LocalCleanupModelStore memory gates and independent 2-strike LoadGuard")
    func storeGatesAndLoadGuard() {
        #expect(LocalCleanupModelStore.isKeyboardEligible(physicalMemory: 8_000_000_000) == true)
        #expect(LocalCleanupModelStore.isKeyboardEligible(physicalMemory: 6_000_000_000) == false)

        let tightMem = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 140 << 20, available: 30 << 20, neural: 0)
        let cleanupOnlyMem = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 134 << 20, available: 36 << 20, neural: 0)
        let okMem = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 110 << 20, available: 60 << 20, neural: 0)
        #expect(LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: tightMem) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: tightMem) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: cleanupOnlyMem) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: cleanupOnlyMem) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: okMem) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: okMem) == true)

        let suite = "cleardictation.test.localcleanup.guard.\(UUID().uuidString)"
        let localGuard = LocalCleanupModelStore.makeLoadGuard(suiteName: suite, build: "42")
        let cohereGuard = CohereNanoLoadGuard(suiteName: suite, build: "42")
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        localGuard.beginLoad()
        localGuard.noteLaunch()
        #expect(localGuard.lastLoadWasInterrupted == false) // 1 strike
        localGuard.beginLoad()
        localGuard.noteLaunch()
        #expect(localGuard.lastLoadWasInterrupted == true) // 2 strikes
        // Cohere Nano guard remains completely independent!
        #expect(cohereGuard.lastLoadWasInterrupted == false)

        // New build clears lockout automatically.
        let nextBuildGuard = LocalCleanupModelStore.makeLoadGuard(suiteName: suite, build: "43")
        #expect(nextBuildGuard.lastLoadWasInterrupted == false)
    }

    @Test("LocalCleanupInstaller installs from a local directory, validates layout, and removes cleanly")
    func localDirectoryInstallAndRemove() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("local-cleanup-test-\(UUID().uuidString)", isDirectory: true)
        let fakeSource = tempRoot.appendingPathComponent("source", isDirectory: true)
        let modelsRoot = tempRoot.appendingPathComponent("models", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        try fm.createDirectory(at: fakeSource.appendingPathComponent("model.mlmodelc", isDirectory: true), withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: fakeSource.appendingPathComponent("model.mlmodelc/coremldata.bin"))
        for name in LocalCleanupModelStore.sidecarFiles + [LocalCleanupModelStore.metadataName] {
            try Data("x".utf8).write(to: fakeSource.appendingPathComponent(name))
        }
        try fm.createDirectory(at: fakeSource.appendingPathComponent("tokenizer", isDirectory: true), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: fakeSource.appendingPathComponent("tokenizer/tokenizer.json"))

        let installedDir = try LocalCleanupInstaller.installFromLocalDirectory(fakeSource, root: modelsRoot, markerTag: "unit-test")
        let installed = LocalCleanupModelStore.installed(in: installedDir)
        #expect(installed != nil)
        #expect(installed?.marker == "local:unit-test")
        #expect(installed?.model.lastPathComponent == LocalCleanupModelStore.fallbackCompiledModelName)

        let freed = LocalCleanupInstaller.remove(root: modelsRoot)
        #expect(freed > 0)
        #expect(LocalCleanupModelStore.installed(in: installedDir) == nil)
    }

    @Test("LocalCleanupInstaller.removeLegacyVersions reclaims clear-local-v1, v2, and v3 without touching current folder")
    func legacyVersionCleanup() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("local-cleanup-legacy-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let v1Dir = tempRoot.appendingPathComponent("clear-local-v1", isDirectory: true)
        let v2Dir = tempRoot.appendingPathComponent("clear-local-v2", isDirectory: true)
        let v2Partial = tempRoot.appendingPathComponent("ClearDictationLocal-v2-mixed84-fast.zip.partial")
        let v3Dir = tempRoot.appendingPathComponent(LocalCleanupModelStore.folderName, isDirectory: true)
        try fm.createDirectory(at: v1Dir, withIntermediateDirectories: true)
        try fm.createDirectory(at: v2Dir, withIntermediateDirectories: true)
        try fm.createDirectory(at: v3Dir, withIntermediateDirectories: true)
        try Data("old1".utf8).write(to: v1Dir.appendingPathComponent("weights.bin"))
        try Data("old2".utf8).write(to: v2Dir.appendingPathComponent("weights.bin"))
        try Data("part".utf8).write(to: v2Partial)
        try Data("new".utf8).write(to: v3Dir.appendingPathComponent("meta.json"))

        LocalCleanupInstaller.removeLegacyVersions(in: tempRoot)
        #expect(!fm.fileExists(atPath: v1Dir.path))
        #expect(!fm.fileExists(atPath: v2Dir.path))
        #expect(!fm.fileExists(atPath: v2Partial.path))
        #expect(fm.fileExists(atPath: v3Dir.appendingPathComponent("meta.json").path))
    }

    @Test("DictationHistoryExport encodes full telemetry, summary percentiles, and active settings as ISO-8601 JSON")
    func historyExportEncodingAndStats() throws {
        var cfg = DictationConfig.default
        cfg.provider = .localCleanup
        cfg.style = .veryCasual
        cfg.vocabulary = ["Oso": "my dog (sounds like 'also')", "Conor": "my son"]

        let items = [
            DictationHistoryItem(
                rawTranscript: "Should we bring also with us?",
                cleanedText: "should we bring Oso with us?",
                transcriptionEngine: .cohereNano,
                provider: .localCleanup,
                model: "Clear Local (LFM3-1.7B)",
                style: .veryCasual,
                language: "en",
                transcriptionMs: 140,
                cleanupMs: 420,
                micStart: CaptureStartupMetrics(
                    totalMs: 240,
                    pageWaitMs: 0,
                    getUserMediaMs: 165,
                    audioGraphMs: 42,
                    firstAudioMs: 28,
                    reusedWebView: true,
                    reusedAudioContext: false,
                    watchdogRecovered: false
                ),
                localCleanup: LocalCleanupMetrics(
                    loadMs: 820,
                    inferMs: 360,
                    cacheHit: false,
                    loadAttempts: 1,
                    evictedPeerBeforeLoad: false,
                    retriedAfterPeerEviction: false,
                    preLoadAvailableMB: 68,
                    postLoadAvailableMB: 59,
                    postLoadNeuralMB: 2261,
                    usedChunkedPrefill: true,
                    prefillMs: 112,
                    decodeMs: 244,
                    promptTokens: 168,
                    outputTokens: 14,
                    chunkCount: 1
                )
            ),
            DictationHistoryItem(
                rawTranscript: "Connor is ready.",
                cleanedText: "Conor is ready",
                transcriptionEngine: .cohereNano,
                provider: .localCleanup,
                model: "Clear Local (LFM3-1.7B)",
                style: .veryCasual,
                language: "en",
                transcriptionMs: 120,
                cleanupMs: 680,
                micStart: CaptureStartupMetrics(
                    totalMs: 180,
                    pageWaitMs: 0,
                    getUserMediaMs: 140,
                    audioGraphMs: 12,
                    firstAudioMs: 22,
                    reusedWebView: true,
                    reusedAudioContext: true,
                    watchdogRecovered: false
                )
            ),
        ]

        let export = DictationHistoryExport(items: items, config: cfg, appVersion: "1.0.2", buildNumber: "119.10")
        #expect(export.itemCount == 2)
        #expect(export.summary.changedCount == 2)
        #expect(export.summary.averageMicStartMs == 210)
        #expect(export.summary.averageTranscriptionMs == 130)
        #expect(export.summary.averageCleanupMs == 550)
        #expect(export.summary.p50CleanupMs == 420)
        #expect(export.summary.p95CleanupMs == 680)
        #expect(export.summary.byModel.count == 1)
        #expect(export.currentSettings?.effectiveVocabulary["Oso"] == "my dog (sounds like 'also')")
        #expect(export.items.first?.totalMs == 560)
        #expect(export.items.first?.micStart?.totalMs == 240)
        #expect(export.items.first?.style == DictationStyle.veryCasual.displayName)

        let jsonStr = try export.encodePrettyJSONString()
        #expect(jsonStr.contains("\"localCleanupRelease\" : \"\(LocalCleanupModelStore.release.tag)\""))
        #expect(jsonStr.contains("\"averageMicStartMs\" : 210"))
        #expect(jsonStr.contains("\"getUserMediaMs\" : 165"))
        #expect(jsonStr.contains("\"loadMs\" : 820"))
        #expect(jsonStr.contains("\"inferMs\" : 360"))
        #expect(jsonStr.contains("\"cacheHit\" : false"))
        #expect(jsonStr.contains("\"preLoadAvailableMB\" : 68"))
        #expect(jsonStr.contains("\"postLoadNeuralMB\" : 2261"))
        #expect(jsonStr.contains("\"usedChunkedPrefill\" : true"))
        #expect(jsonStr.contains("\"prefillMs\" : 112"))
        #expect(jsonStr.contains("\"decodeMs\" : 244"))
        #expect(jsonStr.contains("\"promptTokens\" : 168"))
        #expect(jsonStr.contains("\"outputTokens\" : 14"))
        #expect(jsonStr.contains("\"chunkCount\" : 1"))
        #expect(export.items.first?.localCleanup?.loadAttempts == 1)
        #expect(export.items.last?.localCleanup == nil)

        // Legacy JSON without prefill/decode fields still decodes cleanly with nil optionals.
        let legacyMetricsJSON = Data(#"{"loadMs":0,"inferMs":420,"cacheHit":true,"loadAttempts":0,"evictedPeerBeforeLoad":false,"retriedAfterPeerEviction":false,"preLoadAvailableMB":107,"postLoadNeuralMB":2919}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(LocalCleanupMetrics.self, from: legacyMetricsJSON)
        #expect(decodedLegacy.inferMs == 420)
        #expect(decodedLegacy.postLoadNeuralMB == 2919)
        #expect(decodedLegacy.usedChunkedPrefill == nil)
        #expect(decodedLegacy.prefillMs == nil)
        #expect(decodedLegacy.decodeMs == nil)
        #expect(decodedLegacy.promptTokens == nil)
        #expect(decodedLegacy.outputTokens == nil)
        #expect(decodedLegacy.chunkCount == nil)
        #expect(jsonStr.contains("\"cleanupMs\" : 420"))
        #expect(jsonStr.contains("\"rawTranscript\" : \"Should we bring also with us?\""))
        #expect(jsonStr.contains("\"cleanedText\" : \"should we bring Oso with us?\""))
        #expect(export.suggestedFileName.hasPrefix("ClearDictation-History-"))
        #expect(export.suggestedFileName.hasSuffix(".json"))
    }

    // MARK: - Live Bit-for-Bit Tokenizer & Real-ANE Model Verification (macOS local ML checkout)

    @Test("LocalCleanupTokenizer matches Python AutoTokenizer bit-for-bit across JSON and mmap binary cache")
    func tokenizerBitForBitParity() throws {
        let tokJSON = Self.localExportURL.appendingPathComponent("tokenizer/tokenizer.json")
        guard FileManager.default.fileExists(atPath: tokJSON.path) else {
            return
        }

        let fromJSON = try LocalCleanupTokenizer(jsonURL: tokJSON)
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfm3-tok-test-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        try LocalCleanupTokenizer.buildBinaryCache(fromJSONURL: tokJSON, to: cacheURL)
        let fromBin = try LocalCleanupTokenizer(binaryCacheURL: cacheURL)

        // Golden vectors verified directly against HuggingFace AutoTokenizer in Python.
        let vectors: [(text: String, expectedIDs: [Int32], expectedDecoded: String)] = [
            ("Hello, world!", [35808, 20, 1530, 9], "Hello, world!"),
            (
                "I'm CAN'T won't they're we've you'll he'd",
                [49, 5716, 39464, 32139, 4245, 1400, 685, 4143, 522, 5901, 509, 5515, 449, 5850],
                "I'm CAN'T won't they're we've you'll he'd"
            ),
            (
                "123 4567 $2,500.50 3:30 p.m. HIPAA",
                [9792, 229, 25677, 31, 557, 26, 20, 3790, 22, 1337, 229, 27, 34, 1163, 283, 3663, 22, 403, 5563, 6713],
                "123 4567 $2,500.50 3:30 p.m. HIPAA"
            ),
            (
                "Line 1\nLine 2\r\n   multiple   spaces\n\n",
                [10799, 229, 25, 207, 10799, 229, 26, 52099, 266, 4820, 266, 12413, 8],
                "Line 1\nLine 2\r\n   multiple   spaces\n\n"
            ),
            (
                "café naïve résumé 🚀 emoji & <transcript>test</transcript>",
                [75, 1804, 359, 1615, 6337, 623, 6989, 51020, 89611, 231, 69319, 3465, 900, 927, 5460, 7171, 38, 6093, 780, 5460, 7171, 38],
                "café naïve résumé 🚀 emoji & <transcript>test</transcript>"
            ),
            (
                "<|startoftext|><|im_start|>system\nHi<|im_end|>\n<|im_start|>assistant\n<think></think>",
                [124894, 124899, 23630, 207, 41619, 124900, 207, 124899, 63514, 207, 124901, 124902],
                "system\nHi\nassistant\n<think></think>"
            ),
        ]

        for vector in vectors {
            let idsJSON = fromJSON.encode(vector.text)
            let idsBin = fromBin.encode(vector.text)
            #expect(idsJSON == vector.expectedIDs)
            #expect(idsBin == vector.expectedIDs)
            #expect(fromBin.decode(idsBin, skipSpecialTokens: true) == vector.expectedDecoded)
        }

        // Verify full rendered chat prompt matches Python length (198), first 15, and last 15 IDs.
        var config = DictationConfig.default
        config.provider = .localCleanup
        config.vocabulary = ["Tai": "My friend", "Oso": "My dog"]
        config.snippets = [DictationSnippet(trigger: "my address", expansion: "123 Main St")]
        let cursor = CursorContext(beforeCursor: "Hey, ", afterCursor: " later.")
        let fullPrompt = LocalCleanupPromptBuilder.renderChatPrompt(
            transcript: "um does thai want to get thai food with oh so at 3:30 p.m.?",
            config: config,
            cursorContext: cursor,
            filterDictionary: true
        )
        let fullIDs = fromBin.encode(fullPrompt)
        #expect(fullIDs.count == 198)
        #expect(Array(fullIDs.prefix(15)) == [124894, 124899, 23630, 207, 3582, 17405, 17576, 7902, 13468, 351, 5161, 927, 5460, 7171, 38])
        #expect(Array(fullIDs.suffix(15)) == [283, 3663, 22, 1283, 780, 5460, 7171, 38, 124900, 207, 124899, 63514, 207, 124901, 124902])
    }

    @Test("Live LocalCleanupRuntime runs real 100%-ANE inference on contextual dictionary swap pairs")
    func liveANEContextualSwapPairs() throws {
        #if targetEnvironment(simulator)
        return
        #else
        guard let installed = LocalCleanupModelStore.installed(in: Self.localExportURL, requiresMarker: false) else {
            return
        }

        let runtime = try LocalCleanupRuntime(installed: installed)

        // Pair 1: "Tai" friend vs "Thai" food + "Oso" dog vs "oh so"
        var configA = DictationConfig.default
        configA.provider = .localCleanup
        configA.vocabulary = ["Tai": "My friend", "Oso": "My dog"]
        let outTai = try runtime.clean(
            rawTranscript: "um does thai want to get thai food tonight",
            config: configA
        )
        #expect(outTai.contains("Tai"))
        #expect(outTai.contains("Thai food"))

        let outOso = try runtime.clean(
            rawTranscript: "um can you take oh so for a walk at five",
            config: configA
        )
        #expect(outOso.contains("Oso"))

        // Pair 2: Counterfactual swap — Brian (engineer) vs Bryan (puppy), then swapped!
        var swap1 = DictationConfig.default
        swap1.provider = .localCleanup
        swap1.vocabulary = ["Brian": "engineer on our app team", "Bryan": "our puppy"]
        let resSwap1 = try runtime.clean(
            rawTranscript: "um can brian merge the pull request before lunch",
            config: swap1
        )
        #expect(resSwap1.contains("Brian"))
        #expect(!resSwap1.contains("Bryan"))

        var swap2 = DictationConfig.default
        swap2.provider = .localCleanup
        swap2.vocabulary = ["Brian": "our puppy", "Bryan": "engineer on our app team"]
        let resSwap2 = try runtime.clean(
            rawTranscript: "um can brian merge the pull request before lunch",
            config: swap2
        )
        #expect(resSwap2.contains("Bryan"))
        #expect(!resSwap2.contains("Brian"))

        // Ordinary homophone stays ordinary ("so close" / "oh so close", never "Oso").
        let ordinary = try runtime.clean(
            rawTranscript: "that game was oh so close",
            config: configA
        )
        #expect(!ordinary.contains("Oso"))
        #expect(ordinary.lowercased().contains("so close"))
        #endif
    }

    @Test("Release ZIP verifies SHA-256, unpacks via CohereNanoArchive, compiles mlpackage, and runs fast prefill64 inference")
    func releaseArchiveEndToEndInstall() async throws {
        #if targetEnvironment(simulator)
        return
        #else
        let zipURL = URL(
            fileURLWithPath: "/Users/shamirwehbe/Developer/ml/cleardictation-model/exports/\(LocalCleanupModelStore.release.asset)"
        )
        guard FileManager.default.fileExists(atPath: zipURL.path),
              LocalCleanupModelStore.release.isDownloadConfigured else {
            return
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-cleanup-release-verify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let targetDir = try await LocalCleanupInstaller.install(
            release: LocalCleanupModelStore.release,
            root: tempRoot,
            fetch: { partialURL in
                try FileManager.default.copyItem(at: zipURL, to: partialURL)
            }
        )
        let installed = try #require(
            LocalCleanupModelStore.installed(in: targetDir, release: LocalCleanupModelStore.release, requiresMarker: true)
        )
        #expect(installed.tokenizerCache != nil)
        #expect(installed.licenses != nil)

        let runtime = try LocalCleanupRuntime(installed: installed)
        #expect(runtime.supportsChunkedPrefill == true)
        #expect(runtime.prefillChunkLen == 64)
        #expect(runtime.promptContract == .spanDirect)

        var config = DictationConfig.default
        config.provider = .localCleanup
        config.vocabulary = ["Tai": "My friend"]
        let start = ContinuousClock.now
        let cleaned = try runtime.clean(rawTranscript: "um ask thai if he wants thai food", config: config)
        let elapsed = ContinuousClock.now - start
        #expect(cleaned.contains("Tai"))
        #expect(cleaned.contains("Thai food"))
        #expect(elapsed < .seconds(2))

        // Permanent live ANE regressions covering every real-world dictionary edge case under veryCasual style.
        var realCfg = DictationConfig.default
        realCfg.provider = .localCleanup
        realCfg.style = .veryCasual
        realCfg.vocabulary = [
            "Astrid": "my daughter's name",
            "Conor": "my son's name",
            "Oso": "my dog's name (sounds like ‘also’)",
            "Shamir": "my name",
            "Sophie": "my wife’s name",
            "Wehbe": "my family last name",
            "shamirwehbe@gmail.com": "my email address",
            "shamirwehbe@me.com": "my email address",
        ]
        // 1. Word #0 zero-filler position invariance ("Connor" -> "conor" in 100%-lowercase veryCasual)
        let pos0 = try runtime.clean(
            rawTranscript: "Connor and Astrid didn't make it to school today, there was really bad weather.",
            config: realCfg
        )
        #expect(pos0.contains("conor"))
        #expect(!pos0.contains("connor"))
        #expect(pos0.contains("astrid"))
        #expect(pos0 == pos0.lowercased())

        // 2. Role-collision pet hint ("also" -> "oso", NEVER hijacked to "conor")
        let petKids = try runtime.clean(
            rawTranscript: "Should we bring also with us to pick up the kids?",
            config: realCfg
        )
        #expect(petKids.contains("oso"))
        #expect(!petKids.contains("conor"))
        #expect(petKids == petKids.lowercased())

        // 3. Dual-occurrence in one sentence (first "also" ordinary, second "also" -> "oso")
        let dualAlso = try runtime.clean(
            rawTranscript: "I also want to bring also with us to pick up the kids.",
            config: realCfg
        )
        #expect(dualAlso.contains("also"))
        #expect(dualAlso.contains("oso"))
        #expect(dualAlso == dualAlso.lowercased())

        // 4. Ordinary homophone negative (MUST stay "also", never forced to "oso")
        let ordAlso = try runtime.clean(
            rawTranscript: "I also want to pick up groceries on the way home.",
            config: realCfg
        )
        #expect(ordAlso.contains("also"))
        #expect(!ordAlso.contains("oso"))
        #expect(ordAlso == ordAlso.lowercased())

        // 5. Exact surname without email contamination or dropped silent 'h'
        let surnameOut = try runtime.clean(
            rawTranscript: "My name is Shamir Webby and I'm calling about the appointment.",
            config: realCfg
        )
        #expect(surnameOut.contains("shamir wehbe"))
        #expect(!surnameOut.contains("@"))
        #expect(surnameOut == surnameOut.lowercased())

        // 6. Spoken emails discriminated cleanly by domain (including literal ".com" & fused spans)
        let gmailOut = try runtime.clean(rawTranscript: "Shamir Webby at gmail dot com.", config: realCfg)
        #expect(gmailOut == "shamirwehbe@gmail.com")
        let meOut = try runtime.clean(rawTranscript: "Shamir Webby at me dot com.", config: realCfg)
        #expect(meOut == "shamirwehbe@me.com")
        let meLiteralOut = try runtime.clean(rawTranscript: "Send the contract to shamirwebby at me.com.", config: realCfg)
        #expect(meLiteralOut.contains("shamirwehbe@me.com"))
        // 6b. Unsaved composed email built from dictionary names ("Astrid" + "Wehbe") preserves silent 'h'.
        let astridICloudOut = try runtime.clean(rawTranscript: "Astrid Webby at iCloud dot com.", config: realCfg)
        #expect(astridICloudOut == "astridwehbe@icloud.com")

        // 7. Long 70-word Polished dictation with custom instructions preserves differing dict entries ("Fuses" -> "Fusus")
        var workCfg = realCfg
        workCfg.style = .polishedEmail
        workCfg.customInstructionsEnabled = true
        workCfg.customInstructions = "when i speak a number, it should be a number. for example, (three = 3)"
        workCfg.vocabulary["Axon"] = "the company that i work for"
        workCfg.vocabulary["Axon Body"] = "the body camera that we sell (has different numbered versions (‘3’, ‘4’, etc)"
        workCfg.vocabulary["Fusus"] = "The real time crime platform by Axon"
        let longWorkOut = try runtime.clean(
            rawTranscript: "So we did go to the council meeting. I think it went pretty well. It sounds like they're going to end up purchasing Axon Body 4 because it seems to be better than Axon Body 3 for them. But we were trying to position Fusus, but the councilmen and councilwomen were a little concerned that the community might not. Be okay with how Fuses works and the feature sets that it offers.",
            config: workCfg
        )
        #expect(longWorkOut.contains("Fusus works"))
        #expect(!longWorkOut.contains("Fuses"))
        #endif
    }

    @Test("Mach-O binary UUID invalidates keyboard warmup tokens on same-build sideloads")
    func keyboardWarmupTokenTracksBinaryUUID() {
        if let execURL = Bundle.main.executableURL {
            let uuid = CohereNanoModelStore.readMachOUUID(at: execURL)
            #expect(uuid != nil)
            #expect(uuid?.count == 36)
        }
        let cohereA = CohereNanoModelStore.keyboardWarmupToken(for: "sha", osVersion: "27.2", build: "22", binaryUUID: "UUID-A")
        let cohereB = CohereNanoModelStore.keyboardWarmupToken(for: "sha", osVersion: "27.2", build: "22", binaryUUID: "UUID-B")
        #expect(cohereA != cohereB)

        let localA = LocalCleanupModelStore.keyboardWarmupToken(for: "marker", osVersion: "27.2", build: "22", binaryUUID: "UUID-A")
        let localB = LocalCleanupModelStore.keyboardWarmupToken(for: "marker", osVersion: "27.2", build: "22", binaryUUID: "UUID-B")
        #expect(localA != localB)
    }

    // MARK: - PR #29 Hardening Regressions

    @Test("postDecodeSpellSnap protects emails and URLs while still snapping standalone near-misses")
    func postDecodeSpellSnapPreservesEmailsAndURLs() {
        let vocab: [String: String] = [
            "Shamir": "my name",
            "Wehbe": "my family last name",
            "shamirwehbe@gmail.com": "my email address",
        ]
        let nameCandidates = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "My name is Shamir Webby."
        )
        let emailCandidates = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Send it to Shamir Webby at gmail dot com."
        )
        let combined = nameCandidates + emailCandidates

        // Fused email local-part and URL host MUST stay untouched even when constituent name candidates are present.
        let emailAndURL = LocalCleanupSpanRetriever.postDecodeSpellSnap(
            output: "Send it to shamirwehbe@gmail.com or visit https://shamirwehbe.com/docs.",
            rawTranscript: "Send it to Shamir Webby at gmail dot com.",
            candidates: combined
        )
        #expect(emailAndURL == "Send it to shamirwehbe@gmail.com or visit https://shamirwehbe.com/docs.")

        // Near-miss inside an email local-part MUST NOT be rewritten by single-word name candidates.
        let emailLocalMiss = LocalCleanupSpanRetriever.postDecodeSpellSnap(
            output: "Reach me at webe@gmail.com.",
            rawTranscript: "Reach me at Webby.",
            candidates: nameCandidates
        )
        #expect(emailLocalMiss == "Reach me at webe@gmail.com.")

        // Standalone fused and near-miss names outside emails/URLs still snap cleanly.
        let standaloneFused = LocalCleanupSpanRetriever.postDecodeSpellSnap(
            output: "My name is Shamirwehbe.",
            rawTranscript: "My name is Shamir Webby.",
            candidates: nameCandidates
        )
        #expect(standaloneFused == "My name is Shamir Wehbe.")

        let standaloneSingle = LocalCleanupSpanRetriever.postDecodeSpellSnap(
            output: "My name is Shamir Webe.",
            rawTranscript: "My name is Shamir Webby.",
            candidates: nameCandidates
        )
        #expect(standaloneSingle == "My name is Shamir Wehbe.")
    }

    @Test("postDecodeSpellSnap fixes silent-letter near-misses in unsaved composed emails without breaking untouched or ambiguous emails")
    func composedEmailLocalPartSpellSnap() {
        let vocab: [String: String] = [
            "Astrid": "my daughter's name",
            "Wehbe": "my family last name (sounds like ‘Webby’)",
            "Khai": "my colleague",
            "Sara": "marketing lead",
            "Sarah": "my sister-in-law",
            "Oso": "my dog's name (sounds like ‘also’)",
            "shamirwehbe@gmail.com": "my email address",
        ]

        // 1. Glued First+Last unsaved email (both names in dictionary).
        let astridTr = "Astrid Webby at iCloud dot com."
        let astridCands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: astridTr)
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "astridwebe@icloud.com",
                rawTranscript: astridTr,
                candidates: astridCands
            ) == "astridwehbe@icloud.com"
        )

        // 2. Separator-delimited and digit-suffixed composed emails preserve exact formatting.
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "astrid.webe@icloud.com",
                rawTranscript: astridTr,
                candidates: astridCands
            ) == "astrid.wehbe@icloud.com"
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "astrid_webe23@icloud.com",
                rawTranscript: astridTr,
                candidates: astridCands
            ) == "astrid_wehbe23@icloud.com"
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "astridwebe23@icloud.com",
                rawTranscript: astridTr,
                candidates: astridCands
            ) == "astridwehbe23@icloud.com"
        )

        // 3. Glued email where the first name ("Mike") is NOT in the dictionary (anchored via spoken word).
        let mikeTr = "Send it to Mike Webby at company dot com."
        let mikeCands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: mikeTr)
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Send it to mikewebe@company.com.",
                rawTranscript: mikeTr,
                candidates: mikeCands
            ) == "Send it to mikewehbe@company.com."
        )

        // 4. Adjacent 1-letter initial + surname on a custom TLD (.design).
        let initialTr = "J Webby at acme dot design."
        let initialCands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: initialTr)
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "jwebe@acme.design",
                rawTranscript: initialTr,
                candidates: initialCands
            ) == "jwehbe@acme.design"
        )

        // 5. Prefix transposition near-miss ("kaihsmith" -> "khaismith").
        let khaiTr = "Email Kai Smith at gmail dot com."
        let khaiCands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: khaiTr)
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email kaihsmith@gmail.com.",
                rawTranscript: khaiTr,
                candidates: khaiCands
            ) == "Email khaismith@gmail.com."
        )

        // 6. Single-word surname email on an unsaved domain snaps in lowercase when an email cue was spoken.
        let singleTr = "Reach me at Webby at iCloud dot com."
        let singleCands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: singleTr)
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Reach me at webe@icloud.com.",
                rawTranscript: singleTr,
                candidates: singleCands
            ) == "Reach me at wehbe@icloud.com."
        )

        // 7. Safety negatives:
        // (a) Untouched verbatim word in rawTranscript MUST stay untouched.
        let verbatimTr = "Send it to webe at gmail dot com."
        let verbatimCands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: verbatimTr)
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Send it to webe@gmail.com.",
                rawTranscript: verbatimTr,
                candidates: verbatimCands
            ) == "Send it to webe@gmail.com."
        )

        // (b) Competing dictionary spellings (Sara vs Sarah): exact choice stays untouched, ambiguous miss is not guessed.
        let saraTr = "Email Sarah at company dot com."
        let saraCands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: saraTr)
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email sara@company.com.",
                rawTranscript: saraTr,
                candidates: saraCands
            ) == "Email sara@company.com."
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email sarh@company.com.",
                rawTranscript: saraTr,
                candidates: saraCands
            ) == "Email sarh@company.com."
        )

        // (c) Short 3-letter names (Oso) are never fuzzy-snapped inside composed emails.
        let shortTr = "Send to also at gmail dot com."
        let shortCands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: shortTr)
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Send to ozo@gmail.com.",
                rawTranscript: shortTr,
                candidates: shortCands
            ) == "Send to ozo@gmail.com."
        )

        // (d) Accented transcript names ASCII-folded into emails stay untouched (María != Marie, Zoë != Zoey).
        let accentVocab: [String: String] = [
            "Marie": "my sister",
            "Zoey": "my cousin",
            "O'Neill": "my attorney",
            "Mark": "my coworker",
        ]
        let mariaTr = "Email María at gmail dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email maria@gmail.com.",
                rawTranscript: mariaTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: accentVocab, transcript: mariaTr)
            ) == "Email maria@gmail.com."
        )
        let oneilTr = "Email O'Neil at gmail dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email oneil@gmail.com.",
                rawTranscript: oneilTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: accentVocab, transcript: oneilTr)
            ) == "Email oneil@gmail.com."
        )
        // (e) Verbatim digit-suffixed usernames stay untouched (marc2026 != mark2026).
        let marcTr = "Tell Mark to email marc2026 at company dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Tell Mark to email marc2026@company.com.",
                rawTranscript: marcTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: accentVocab, transcript: marcTr)
            ) == "Tell Mark to email marc2026@company.com."
        )

        // (f) Stopwords in prose ("to", "in", "an") NEVER act as anchors slicing unrelated emails.
        let stopVocab: [String: String] = [
            "Lane": "my coworker",
            "Cora": "my manager",
        ]
        let tolanTr = "Tell Lane to email T. Olan at acme dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Tell Lane to email tolan@acme.com.",
                rawTranscript: tolanTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: stopVocab, transcript: tolanTr)
            ) == "Tell Lane to email tolan@acme.com."
        )
        let corinTr = "Ask Cora to check in and email C. Orin at acme dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Ask Cora to check in and email corin@acme.com.",
                rawTranscript: corinTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: stopVocab, transcript: corinTr)
            ) == "Ask Cora to check in and email corin@acme.com."
        )

        // (g) Non-ASCII email local-parts, URLs with `@` userinfo, and Mastodon handles stay untouched.
        let cesarTr = "Ask Sara to email César at company dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Ask Sara to email césar@company.com.",
                rawTranscript: cesarTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: cesarTr)
            ) == "Ask Sara to email césar@company.com."
        )
        let urlUserinfoTr = "Email Mike Webby or open https://mikewebby@company.com/docs."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email Mike Wehbe or open https://mikewebe@company.com/docs.",
                rawTranscript: urlUserinfoTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: urlUserinfoTr)
            ) == "Email Mike Wehbe or open https://mikewebe@company.com/docs."
        )
        let mastodonTr = "Follow @Webby@mastodon.social and email Webby at icloud dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Follow @webe@mastodon.social and email webe@icloud.com.",
                rawTranscript: mastodonTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: mastodonTr)
            ) == "Follow @webe@mastodon.social and email wehbe@icloud.com."
        )

        // (h) Case A ambiguity (Tober vs Tobor) never falls through into Case B (Barr), and
        //     `sara+sarh@company.com` stays untouched despite `sara` already appearing in local.
        let ambigVocab: [String: String] = [
            "Tober": "friend one",
            "Tobor": "friend two",
            "Barr": "my attorney",
        ]
        let ambigTr = "Tell Barr to email Tober at company dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Tell Barr to email tobar@company.com.",
                rawTranscript: ambigTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: ambigVocab, transcript: ambigTr)
            ) == "Tell Barr to email tobar@company.com."
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email sara+sarh@company.com.",
                rawTranscript: saraTr,
                candidates: saraCands
            ) == "Email sara+sarh@company.com."
        )

        // (i) Substring overlap inside another name ("mikhailkaih" contains "khai" inside "mikhail")
        //     still snaps cleanly, plus `+tag` addressing, case preservation, domain immutability,
        //     multiple emails in one utterance, and Turkish İ prefix safety.
        let mikhailTr = "Email Mikhail Kai at company dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email mikhailkaih@company.com.",
                rawTranscript: mikhailTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: mikhailTr)
            ) == "Email mikhailkhai@company.com."
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "astridwebe+work@icloud.com",
                rawTranscript: astridTr,
                candidates: astridCands
            ) == "astridwehbe+work@icloud.com"
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "AstridWebe@icloud.com",
                rawTranscript: astridTr,
                candidates: astridCands
            ) == "AstridWehbe@icloud.com"
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "ASTRIDWEBE@ICLOUD.COM",
                rawTranscript: astridTr,
                candidates: astridCands
            ) == "ASTRIDWEHBE@ICLOUD.COM"
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email info@webe.com.",
                rawTranscript: singleTr,
                candidates: singleCands
            ) == "Email info@webe.com."
        )
        let multiTr = "Email Astrid Webby at iCloud dot com or Mike Webby at company dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Email astridwebe@icloud.com or mikewebe@company.com.",
                rawTranscript: multiTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: multiTr)
            ) == "Email astridwehbe@icloud.com or mikewehbe@company.com."
        )
        let turkishTr = "İstanbul Astrid Webby at iCloud dot com."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "İstanbul astridwebe@icloud.com.",
                rawTranscript: turkishTr,
                candidates: LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: turkishTr)
            ) == "İstanbul astridwehbe@icloud.com."
        )
    }

    @Test("Retriever handles case-expanding Unicode, URL schemes, slash acronyms, and curly apostrophes")
    func retrieverHandlesUnicodeURLSchemesSlashAcronymsAndCurlyApostrophe() {
        // 1. Turkish dotted İ expands UTF-16 length when lowercased; spoken email lookup must not crash.
        let emailVocab: [String: String] = [
            "shamirwehbe@gmail.com": "my email address",
        ]
        let unicodeEmail = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: emailVocab,
            transcript: "İstanbul Shamir Webby at gmail dot com."
        )
        #expect(unicodeEmail.map(\.term) == ["shamirwehbe@gmail.com"])

        // 2. Dictionary URLs saved with https:// or www. still match spoken/literal domain spans.
        let urlVocab: [String: String] = [
            "https://pinecrestlabs.io/docs": "API documentation",
            "www.veltrix.ai/status": "status dashboard",
        ]
        let schemeMatch = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: urlVocab,
            transcript: "Check pinecrestlabs dot io slash docs for the guide."
        )
        #expect(schemeMatch.contains(where: { $0.term == "https://pinecrestlabs.io/docs" }))
        let wwwMatch = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: urlVocab,
            transcript: "Check veltrix.ai/status for uptime."
        )
        #expect(wwwMatch.contains(where: { $0.term == "www.veltrix.ai/status" }))

        // 3. Slash acronyms (CI/CD, UI/UX) route through normal retrieval without needing URL cues.
        let acronymVocab: [String: String] = [
            "CI/CD": "build automation pipeline",
            "UI/UX": "interface design",
        ]
        let acronyms = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: acronymVocab,
            transcript: "We updated our CI CD pipeline and UI UX layout.",
            useG2P: true
        )
        #expect(acronyms.contains(where: { $0.term == "CI/CD" }))
        #expect(acronyms.contains(where: { $0.term == "UI/UX" }))

        // 4. Curly apostrophe inside words matches straight apostrophe identically in G2P & retrieval.
        #expect(
            LocalCleanupPhonetics.shared.phonemes(for: "Nick\u{2019}s")
                == LocalCleanupPhonetics.shared.phonemes(for: "Nick's")
        )
        let curlyNyx = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: ["Nyx": "my cat's name"],
            transcript: "Can you feed Nick\u{2019}s before we leave?",
            useG2P: true
        )
        #expect(curlyNyx.contains(where: { $0.term == "Nyx" }))
    }

    @Test("Email retrieval enforces explicit domain compatibility and local-part isolation across personas")
    func emailRetrievalDomainCompatibilityAndLocalPartIsolation() {
        let familyVocab: [String: String] = [
            "Astrid": "my daughter's name",
            "Conor": "my son's name",
            "Shamir": "my name",
            "Wehbe": "my family last name",
            "shamirwehbe@gmail.com": "my email address",
            "shamirwehbe@me.com": "my email address",
        ]

        // 1. Mismatched explicit domain + different person must NEVER hijack to a saved email.
        let conorICloud = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: familyVocab,
            transcript: "Connor Webby at iCloud.com"
        )
        #expect(conorICloud.map(\.term) == ["Conor", "Wehbe"])
        #expect(!conorICloud.contains(where: { $0.term.contains("@") }))

        // 2. Different person sharing a surname on the SAME domain must STILL not hijack.
        let conorGmail = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: familyVocab,
            transcript: "Connor Webby at gmail.com"
        )
        #expect(conorGmail.map(\.term) == ["Conor", "Wehbe"])
        #expect(!conorGmail.contains(where: { $0.term == "shamirwehbe@gmail.com" }))

        let conorExactSurnameGmail = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: familyVocab,
            transcript: "Connor Wehbe at gmail.com"
        )
        #expect(!conorExactSurnameGmail.contains(where: { $0.term == "shamirwehbe@gmail.com" }))

        // 3. Generic coworker/family persona: Bob Smith must never hijack alice.smith or alicesmith.
        let genericVocab: [String: String] = [
            "Alice": "my manager",
            "Smith": "our team surname",
            "alice.smith@gmail.com": "Alice's email",
            "alicesmith@outlook.com": "Alice's personal email",
        ]
        let bobGmail = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: genericVocab,
            transcript: "Send the deck to Bob Smith at gmail dot com."
        )
        #expect(!bobGmail.contains(where: { $0.term == "alice.smith@gmail.com" }))
        let bobOutlook = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: genericVocab,
            transcript: "Forward it to Bob Smith at outlook dot com."
        )
        #expect(!bobOutlook.contains(where: { $0.term == "alicesmith@outlook.com" }))
        let aliceDifferentDomain = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: genericVocab,
            transcript: "Email Alice Smith at icloud dot com."
        )
        #expect(!aliceDifferentDomain.contains(where: { $0.term.contains("@") }))

        // 4. Legitimate ASR domain mishearing on a custom TLD (`obian.law` <-> `o-brien.law`) still matches.
        let customDomainVocab: [String: String] = [
            "maya@o-brien.law": "work email",
            "maya.patel@fastmail.com": "personal email",
        ]
        let customDom = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: customDomainVocab,
            transcript: "Send the redlines to maya@obian.law and copy mayapatel@fastmail.com."
        )
        #expect(customDom.contains(where: { $0.term == "maya@o-brien.law" }))
        #expect(customDom.contains(where: { $0.term == "maya.patel@fastmail.com" }))

        // 5. Legitimate leading non-stopword verb before the user's own email still matches.
        let tellOwnEmail = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: familyVocab,
            transcript: "Tell Shamir Webby at gmail dot com right away."
        )
        #expect(tellOwnEmail.contains(where: { $0.term == "shamirwehbe@gmail.com" }))

        let samirSlip = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: familyVocab,
            transcript: "Samir Webby at gmail dot com."
        )
        #expect(samirSlip.contains(where: { $0.term == "shamirwehbe@gmail.com" }))
    }

    @Test("Glued email local-part decomposition fixes unsaved composed emails safely without touching English words or competing siblings")
    func gluedEmailLocalPartDecompositionAndSafety() {
        let vocab: [String: String] = [
            "Astrid": "my daughter's name",
            "Conor": "my son's name",
            "Oso": "my dog's name (sounds like ‘also’)",
            "Shamir": "my name",
            "Wehbe": "my family last name",
            "Sara": "marketing coworker",
            "Sarah": "my sister-in-law",
            "Thibodeaux": "client surname",
            "Claire": "account executive",
            "shamirwehbe@gmail.com": "my email address",
            "shamirwehbe@me.com": "my email address",
        ]

        // 1. Two dictionary names glued before `at <domain>` or `@<domain>`, including non-stopword lead prose.
        let astridSpoken = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Can you also send a copy to astridwebby at iCloud.com?"
        )
        #expect(astridSpoken.contains(where: { $0.span == "astridwebby" && $0.term == "astridwehbe" && $0.reason == "composed_email_local" }))
        #expect(astridSpoken.contains(where: { $0.span == "also" && $0.term == "Oso" }))

        let astridLiteral = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "CC my daughter astridwebby@iCloud.com please."
        )
        #expect(astridLiteral.contains(where: { $0.span == "astridwebby" && $0.term == "astridwehbe" }))

        let conorGluedGmail = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Ask connorwebby at gmail.com to review it."
        )
        #expect(conorGluedGmail.contains(where: { $0.span == "connorwebby" && $0.term == "conorwehbe" }))
        #expect(!conorGluedGmail.contains(where: { $0.term == "shamirwehbe@gmail.com" }))

        // Generic persona two-name glued email (`claire` + `tibido` -> `clairethibodeaux`).
        let genericGlued = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Email clairetibido at acme dot org."
        )
        #expect(genericGlued.contains(where: { $0.span == "clairetibido" && $0.term == "clairethibodeaux" }))

        // 2. Known English first name or 1-letter initial + dictionary surname.
        let johnGlued = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Send a copy to johnwebby at iCloud.com."
        )
        #expect(johnGlued.contains(where: { $0.span == "johnwebby" && $0.term == "johnwehbe" }))

        let initialGlued = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Forward it to jwebby at company dot com."
        )
        #expect(initialGlued.contains(where: { $0.span == "jwebby" && $0.term == "jwehbe" }))

        // 3. Safety negatives:
        // (a) Saved `@` email owns the span — no redundant glued local-part candidate.
        let savedMe = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Send it to shamirwebby at me.com."
        )
        #expect(savedMe.map(\.term) == ["shamirwehbe@me.com"])

        // (b) Real English words in cmudict.bin are never sliced.
        let englishLocal = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Contact webmaster@company.com or marketing@company.com or support@company.com."
        )
        #expect(!englishLocal.contains(where: { $0.reason == "composed_email_local" }))

        // (c) Competing sibling spellings (`Sara` vs `Sarah`) refuse to guess.
        let competing = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Send it to sarawebby at icloud.com."
        )
        #expect(!competing.contains(where: { $0.reason == "composed_email_local" }))

        // (d) Already-exact glued names emit no no-op candidate.
        let alreadyExact = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Send it to astridwehbe at icloud.com."
        )
        #expect(!alreadyExact.contains(where: { $0.reason == "composed_email_local" }))

        // (e) Digit-containing local-parts stay untouched.
        let digits = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Send it to astridwebby23 at icloud.com."
        )
        #expect(!digits.contains(where: { $0.reason == "composed_email_local" }))
    }

    @Test("Single-word dictionary spans do not swallow trailing vowel words or cross commas")
    func singleWordSpansStayTightAcrossCommasAndTrailingVowels() {
        let vocab: [String: String] = [
            "Conor": "my son's name",
            "Wehbe": "my family last name",
            "Oso": "my dog's name (sounds like ‘also’)",
            "Sara": "my coworker",
        ]

        // 1. Must NOT emit `"Connor, I" => Conor` or `"Connor a" => Conor`.
        let commaI = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Connor, I said."
        )
        #expect(commaI.map(\.span) == ["Connor"])
        #expect(commaI.map(\.term) == ["Conor"])

        let trailingA = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Give Connor a call later."
        )
        #expect(trailingA.map(\.span) == ["Connor"])
        #expect(trailingA.map(\.term) == ["Conor"])

        let surnameCommaI = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Tell Webby, I said hi."
        )
        #expect(surnameCommaI.map(\.span) == ["Webby"])
        #expect(surnameCommaI.map(\.term) == ["Wehbe"])

        let genericTrailingI = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Tell Sarah I am on my way."
        )
        #expect(genericTrailingI.map(\.span) == ["Sarah"])
        #expect(genericTrailingI.map(\.term) == ["Sara"])

        // 2. Short syllable-split homophones across a comma (`"Oh, so"` -> `Oso`) still match cleanly.
        let ohSo = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Oh, so webby!"
        )
        #expect(ohSo.contains(where: { $0.span == "Oh, so" && $0.term == "Oso" }))
        #expect(ohSo.contains(where: { $0.span == "webby" && $0.term == "Wehbe" }))
    }

    @Test("A saved snippet link the model misspelled is restored")
    func misspelledSnippetLinks() {
        func expand(_ output: String, _ snippets: [String: String], raw: String) -> String {
            LocalCleanupPromptBuilder.expandUnexpandedSnippets(in: output, snippets: snippets, rawTranscript: raw)
        }
        let app = ["app": "ClearDictation.app", "okay": "ok"]
        for output in ["cleardication.app", "cleardiction.app", "Cleardication.app"] {
            let fixed = expand("download the \(output)", app, raw: "Download the app.")
            #expect(fixed == "download the ClearDictation.app")
            let casual = ClearDictationConstants.restoreSnippetURLCase(
                in: ClearDictationConstants.applyVeryCasualStyle(fixed), snippets: app, rawTranscript: "Download the app."
            )
            #expect(casual == "download the ClearDictation.app")
        }
        // Left alone: trigger not spoken, link said aloud, another saved link, and different digits.
        #expect(expand("see cleardication.app", app, raw: "See cleardication.app") == "see cleardication.app")
        let two = ["home link": "https://example.com/pageA", "work link": "https://example.com/pageB"]
        #expect(expand("see https://example.com/pageB", two, raw: "see home link") == "see https://example.com/pageB")
        let room = ["room link": "example.com/room1"]
        #expect(expand("join example.com/room2", room, raw: "join room link") == "join example.com/room2")
        // An email's capitals are not treated as a domain.
        #expect(ClearDictationConstants.restoreSnippetURLCase(
            in: "write foo.bar@gmail.com", snippets: ["my email": "Foo.Bar@Gmail.com"], rawTranscript: "write my email"
        ) == "write foo.bar@gmail.com")
    }

    @Test("levenshtein handles empty strings safely and expandUnexpandedSnippets never cascades across expansions")
    func levenshteinEmptyStringsAndSinglePassSnippets() {
        #expect(LocalCleanupPromptBuilder.levenshtein("", "abc", maxDistance: 3) == 3)
        #expect(LocalCleanupPromptBuilder.levenshtein("abc", "", maxDistance: 3) == 3)
        #expect(LocalCleanupPromptBuilder.levenshtein("", "", maxDistance: 3) == 0)
        #expect(LocalCleanupPromptBuilder.levenshtein("", "abcd", maxDistance: 2) == 3)

        // Single-pass snippet expansion: expanding "my info" to text containing "work email" must NOT
        // trigger a second expansion of "work email".
        let snippets: [String: String] = [
            "my info": "contact work email",
            "work email": "boss@example.com",
        ]
        let expanded = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Please share my info today.",
            snippets: snippets
        )
        #expect(expanded == "Please share contact work email today.")

        // Even when the LLM itself already expanded "my info" -> "contact work email", post-decode
        // fallback scoped by rawTranscript must NEVER cascade-expand "work email" which was never spoken.
        let postLLM = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Please share contact work email with the vendor.",
            snippets: snippets,
            rawTranscript: "Please share my info with the vendor."
        )
        #expect(postLLM == "Please share contact work email with the vendor.")

        // Without a raw transcript (`rawTranscript == nil`): when the model already expanded "my info" to
        // "contact work email", the protected already-present expansion span must STILL block
        // cascading "work email" inside it, while still expanding a separate standalone trigger.
        let postLLMWithoutRaw = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Please share contact work email with the vendor.",
            snippets: snippets,
            rawTranscript: nil
        )
        #expect(postLLMWithoutRaw == "Please share contact work email with the vendor.")

        let postLLMMixedWithoutRaw = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Please share contact work email and CC work email.",
            snippets: snippets,
            rawTranscript: nil
        )
        #expect(postLLMMixedWithoutRaw == "Please share contact work email and CC boss@example.com.")

        // URL/token inside an already-expanded snippet must not be corrupted by a shorter trigger,
        // both with and without `rawTranscript`, while a standalone occurrence outside still expands.
        let urlSnippets: [String: String] = [
            "my cal": "https://cal.com/shamir",
            "cal": "California",
        ]
        #expect(
            LocalCleanupPromptBuilder.expandUnexpandedSnippets(
                in: "Book at https://cal.com/shamir.",
                snippets: urlSnippets,
                rawTranscript: "Book at my cal."
            ) == "Book at https://cal.com/shamir."
        )
        #expect(
            LocalCleanupPromptBuilder.expandUnexpandedSnippets(
                in: "Book at https://cal.com/shamir and visit cal.",
                snippets: urlSnippets,
                rawTranscript: nil
            ) == "Book at https://cal.com/shamir and visit California."
        )

        // A shorter already-present expansion ("hello") must NOT block a longer unexpanded trigger
        // ("hello world") that strictly encompasses it.
        let encompassingSnippets: [String: String] = [
            "hi": "hello",
            "hello world": "Hello, World!",
        ]
        #expect(
            LocalCleanupPromptBuilder.expandUnexpandedSnippets(
                in: "Say hello world today.",
                snippets: encompassingSnippets,
                rawTranscript: nil
            ) == "Say Hello, World! today."
        )
    }

    @Test("LocalCleanupTokenizer rejects corrupt binary headers safely and splitLongTranscript preserves emails/decimals")
    func tokenizerHeaderValidationAndSentenceSplitting() throws {
        let (tok, binURL, cleanupURLs) = try makeMinimalByteLevelTokenizer()
        defer {
            for url in cleanupURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let validData = try Data(contentsOf: binURL)

        func writeMutated(_ mutate: (inout Data) -> Void) throws -> URL {
            var copy = validData
            mutate(&copy)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("tok-corrupt-\(UUID().uuidString).bin")
            try copy.write(to: url)
            return url
        }

        // 1. Huge addedTokenCount exceeding file size must fail cleanly before reserveCapacity.
        let oomURL = try writeMutated { data in
            var huge = UInt32(100_000_000).littleEndian
            withUnsafeBytes(of: &huge) { data.replaceSubrange(28..<32, with: $0) }
        }
        defer { try? FileManager.default.removeItem(at: oomURL) }
        #expect(throws: LocalCleanupTokenizer.TokenizerError.self) {
            _ = try LocalCleanupTokenizer(binaryCacheURL: oomURL)
        }

        // 2. UInt64 offset overflow (> Int.max) must throw invalidBinaryCache instead of trapping.
        let overflowURL = try writeMutated { data in
            var hugeOffset = UInt64.max.littleEndian
            withUnsafeBytes(of: &hugeOffset) { data.replaceSubrange(40..<48, with: $0) }
        }
        defer { try? FileManager.default.removeItem(at: overflowURL) }
        #expect(throws: LocalCleanupTokenizer.TokenizerError.self) {
            _ = try LocalCleanupTokenizer(binaryCacheURL: overflowURL)
        }

        // 3. Unaligned vocabHashOffset (not 4-byte aligned) must throw invalidBinaryCache.
        let unalignedURL = try writeMutated { data in
            var badOffset = UInt64(97).littleEndian
            withUnsafeBytes(of: &badOffset) { data.replaceSubrange(40..<48, with: $0) }
        }
        defer { try? FileManager.default.removeItem(at: unalignedURL) }
        #expect(throws: LocalCleanupTokenizer.TokenizerError.self) {
            _ = try LocalCleanupTokenizer(binaryCacheURL: unalignedURL)
        }

        // 4. splitLongTranscript keeps emails, decimals, versions, and URLs intact across chunks.
        let transcript = "Send $2.50 to shamirwehbe@gmail.com on iOS 27.2. Check pinecrestlabs.io/docs right now! Are we ready?"
        let chunks = LocalCleanupRuntime.splitLongTranscript(
            transcript,
            tokenizer: tok,
            maxTokensPerChunk: 55
        )
        #expect(chunks.count >= 2)
        let rejoined = chunks.joined(separator: " ")
        #expect(rejoined == transcript)
        #expect(chunks.contains(where: { $0.contains("shamirwehbe@gmail.com") }))
        #expect(chunks.contains(where: { $0.contains("$2.50") }))
        #expect(chunks.contains(where: { $0.contains("27.2") }))
        #expect(chunks.contains(where: { $0.contains("pinecrestlabs.io/docs") }))
    }

    @Test("LocalCleanupInstaller.removeLegacyVersions preserves custom release partial archives")
    func legacyVersionCleanupPreservesCustomPartial() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("local-cleanup-custom-partial-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let customPartial = tempRoot.appendingPathComponent("CustomLocal-v4.zip.partial")
        let oldPartial = tempRoot.appendingPathComponent("ClearDictationLocal-v2-mixed84-fast.zip.partial")
        try Data("keep".utf8).write(to: customPartial)
        try Data("drop".utf8).write(to: oldPartial)

        LocalCleanupInstaller.removeLegacyVersions(in: tempRoot, keepingPartialNamed: "CustomLocal-v4.zip.partial")
        #expect(fm.fileExists(atPath: customPartial.path))
        #expect(!fm.fileExists(atPath: oldPartial.path))
    }

    // MARK: - Phase 1 Hardening & Multi-Architecture Tests

    @Test("embed_dedup_manifest extracts int8 and int4 blobs with SHA-256 verification and rejects corruption")
    func embedDedupManifestExtractionAndValidation() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("embed-dedup-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        // 1. Multi-chunk INT4 extraction with SHA-256 verification.
        let vocabInt4 = 6
        let hiddenInt4 = 8 // 4 packed bytes per row
        let chunk1Rows = 2
        let chunk2Rows = 4
        let c1Data = Data([0x10, 0x32, 0x54, 0x76, 0x98, 0xBA, 0xDC, 0xFE])
        let c2Data = Data((0..<(chunk2Rows * (hiddenInt4 / 2))).map { UInt8(($0 * 17 + 3) & 0xFF) })
        let c1Scales = float16Data([0.25, 0.5])
        let c2Scales = float16Data([0.125, 0.75, 1.0, 0.0625])
        let expectedEmbedInt4 = c1Data + c2Data
        let expectedScalesInt4 = c1Scales + c2Scales
        let embedInt4SHA = sha256Hex(expectedEmbedInt4)
        let scalesInt4SHA = sha256Hex(expectedScalesInt4)

        let (pkgInt4, manifestInt4) = try makeSyntheticDedupPackage(
            in: tmp.appendingPathComponent("int4", isDirectory: true),
            embedDType: "int4",
            blobDTypeCode: 8,
            vocabSize: vocabInt4,
            hiddenSize: hiddenInt4,
            chunks: [
                (rows: chunk1Rows, data: c1Data, scales: c1Scales),
                (rows: chunk2Rows, data: c2Data, scales: c2Scales),
            ],
            expectedEmbedSHA256: embedInt4SHA,
            expectedScalesSHA256: scalesInt4SHA
        )
        let outInt4 = tmp.appendingPathComponent("out-int4", isDirectory: true)
        try fm.createDirectory(at: outInt4, withIntermediateDirectories: true)
        let extractedInt4 = try LocalCleanupInstaller.extractDedupEmbeddings(
            manifestURL: manifestInt4,
            packageURL: pkgInt4,
            destinationDir: outInt4
        )
        #expect(extractedInt4.embedDType == .int4)
        #expect(extractedInt4.embedURL.lastPathComponent == LocalCleanupModelStore.embedTokensInt4Name)
        #expect(extractedInt4.embedSHA256 == embedInt4SHA)
        #expect(extractedInt4.scalesSHA256 == scalesInt4SHA)
        #expect(try Data(contentsOf: extractedInt4.embedURL) == expectedEmbedInt4)
        #expect(try Data(contentsOf: extractedInt4.scalesURL) == expectedScalesInt4)

        // 2. INT8 extraction with legacy v1 manifest (no embed_dtype/blob_dtype_code defaults to int8).
        let vocabInt8 = 4
        let hiddenInt8 = 8
        let i8Data = Data((0..<(vocabInt8 * hiddenInt8)).map { UInt8($0 & 0xFF) })
        let i8Scales = float16Data([0.5, 0.25, 0.125, 1.0])
        let (pkgInt8, manifestInt8) = try makeSyntheticDedupPackage(
            in: tmp.appendingPathComponent("int8", isDirectory: true),
            embedDType: nil,
            blobDTypeCode: nil,
            vocabSize: vocabInt8,
            hiddenSize: hiddenInt8,
            chunks: [(rows: vocabInt8, data: i8Data, scales: i8Scales)],
            expectedEmbedSHA256: sha256Hex(i8Data),
            expectedScalesSHA256: sha256Hex(i8Scales)
        )
        let outInt8 = tmp.appendingPathComponent("out-int8", isDirectory: true)
        try fm.createDirectory(at: outInt8, withIntermediateDirectories: true)
        let extractedInt8 = try LocalCleanupInstaller.extractDedupEmbeddings(
            manifestURL: manifestInt8,
            packageURL: pkgInt8,
            destinationDir: outInt8
        )
        #expect(extractedInt8.embedDType == .int8)
        #expect(try Data(contentsOf: extractedInt8.embedURL) == i8Data)
        #expect(try Data(contentsOf: extractedInt8.scalesURL) == i8Scales)

        // 3. Corrupt expected_embed_sha256 throws checksumMismatch and cleans up temp files.
        let (_, badEmbedHashManifest) = try makeSyntheticDedupPackage(
            in: tmp.appendingPathComponent("bad-embed-sha", isDirectory: true),
            embedDType: "int4",
            blobDTypeCode: 8,
            vocabSize: vocabInt4,
            hiddenSize: hiddenInt4,
            chunks: [
                (rows: chunk1Rows, data: c1Data, scales: c1Scales),
                (rows: chunk2Rows, data: c2Data, scales: c2Scales),
            ],
            expectedEmbedSHA256: String(repeating: "0", count: 64),
            expectedScalesSHA256: scalesInt4SHA
        )
        let outBadHash = tmp.appendingPathComponent("out-bad-hash", isDirectory: true)
        try fm.createDirectory(at: outBadHash, withIntermediateDirectories: true)
        #expect(throws: LocalCleanupInstaller.InstallError.checksumMismatch) {
            _ = try LocalCleanupInstaller.extractDedupEmbeddings(
                manifestURL: badEmbedHashManifest,
                packageURL: pkgInt4,
                destinationDir: outBadHash
            )
        }
        #expect((try fm.contentsOfDirectory(atPath: outBadHash.path)).isEmpty)

        // 4. Corrupt expected_scales_sha256 throws checksumMismatch.
        let (_, badScalesHashManifest) = try makeSyntheticDedupPackage(
            in: tmp.appendingPathComponent("bad-scales-sha", isDirectory: true),
            embedDType: "int4",
            blobDTypeCode: 8,
            vocabSize: vocabInt4,
            hiddenSize: hiddenInt4,
            chunks: [
                (rows: chunk1Rows, data: c1Data, scales: c1Scales),
                (rows: chunk2Rows, data: c2Data, scales: c2Scales),
            ],
            expectedEmbedSHA256: embedInt4SHA,
            expectedScalesSHA256: String(repeating: "f", count: 64)
        )
        #expect(throws: LocalCleanupInstaller.InstallError.checksumMismatch) {
            _ = try LocalCleanupInstaller.extractDedupEmbeddings(
                manifestURL: badScalesHashManifest,
                packageURL: pkgInt4,
                destinationDir: outBadHash
            )
        }

        // 5. Corrupt blob header sentinel & path traversal source throw invalidBundle.
        let (badSentinelPkg, badSentinelManifest) = try makeSyntheticDedupPackage(
            in: tmp.appendingPathComponent("bad-sentinel", isDirectory: true),
            embedDType: "int4",
            blobDTypeCode: 8,
            vocabSize: vocabInt4,
            hiddenSize: hiddenInt4,
            chunks: [
                (rows: chunk1Rows, data: c1Data, scales: c1Scales),
                (rows: chunk2Rows, data: c2Data, scales: c2Scales),
            ],
            sentinelOverride: 0xCAFE_BABE
        )
        #expect(throws: LocalCleanupInstaller.InstallError.invalidBundle) {
            _ = try LocalCleanupInstaller.extractDedupEmbeddings(
                manifestURL: badSentinelManifest,
                packageURL: badSentinelPkg,
                destinationDir: outBadHash
            )
        }

        let (_, traversalManifest) = try makeSyntheticDedupPackage(
            in: tmp.appendingPathComponent("traversal", isDirectory: true),
            embedDType: "int4",
            blobDTypeCode: 8,
            vocabSize: vocabInt4,
            hiddenSize: hiddenInt4,
            chunks: [
                (rows: chunk1Rows, data: c1Data, scales: c1Scales),
                (rows: chunk2Rows, data: c2Data, scales: c2Scales),
            ],
            sourceOverride: "../outside/Data/com.apple.CoreML/weights/weight.bin"
        )
        #expect(throws: LocalCleanupInstaller.InstallError.invalidBundle) {
            _ = try LocalCleanupInstaller.extractDedupEmbeddings(
                manifestURL: traversalManifest,
                packageURL: pkgInt4,
                destinationDir: outBadHash
            )
        }
    }

    @Test("Packed embed_tokens.int4 signed two's-complement nibble decoding matches Python bit-for-bit")
    func int4EmbeddingNibbleDecodingParity() {
        let allBytes = Array(UInt8(0)...UInt8(255))
        let scales: [Float16] = [Float16(1.0), Float16(0.125), Float16(0.03125), Float16(-0.5), Float16(0.0)]

        for scale in scales {
            var decoded = [Float16](repeating: 0, count: allBytes.count * 2)
            allBytes.withUnsafeBufferPointer { srcBuf in
                decoded.withUnsafeMutableBufferPointer { dstBuf in
                    LocalCleanupRuntime.decodeInt4EmbeddingRow(packed: srcBuf, scale: scale, into: dstBuf)
                }
            }
            for (idx, byte) in allBytes.enumerated() {
                let rawLo = Int(byte & 0x0F)
                let pyLo = rawLo >= 8 ? rawLo - 16 : rawLo
                let rawHi = Int((byte >> 4) & 0x0F)
                let pyHi = rawHi >= 8 ? rawHi - 16 : rawHi

                let expectedLo = Float16(Float(pyLo) * Float(scale))
                let expectedHi = Float16(Float(pyHi) * Float(scale))
                #expect(decoded[idx * 2].bitPattern == expectedLo.bitPattern)
                #expect(decoded[idx * 2 + 1].bitPattern == expectedHi.bitPattern)
            }
        }

        // Spot-check negative nibbles (-7..-1) and positive nibbles (0..7) explicitly.
        // Byte 0x79 -> lo = 0x9 (-7), hi = 0x7 (+7); Byte 0xF1 -> lo = 0x1 (+1), hi = 0xF (-1)
        let spot: [UInt8] = [0x79, 0xF1, 0x80]
        var out = [Float16](repeating: 0, count: 6)
        spot.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { d in
                LocalCleanupRuntime.decodeInt4EmbeddingRow(packed: s, scale: Float16(0.5), into: d)
            }
        }
        #expect(out == [Float16(-3.5), Float16(3.5), Float16(0.5), Float16(-0.5), Float16(0.0), Float16(-4.0)])
    }

    @Test("Dynamic meta.json parsing supports lfm3 (48k/128k) and lfm2 (32k/65k) and prompt builder gates think tags")
    func multiArchitectureMetadataAndChatPrompt() throws {
        // 1. LFM3 pruned 48k int4
        let lfm3PrunedJSON = """
        {
          "model_type": "lfm3",
          "hidden_size": 2048,
          "vocab_size": 48000,
          "num_attn_layers": 11,
          "num_conv_layers": 13,
          "num_kv_heads": 4,
          "head_dim": 128,
          "k_conv": 7,
          "sliding_window": 256,
          "max_seq_len": 512,
          "num_chunks": 3,
          "chunk_sizes": [16000, 16000, 16000],
          "prefill_chunk_len": 64,
          "prompt_contract": "span_direct",
          "embed_dtype": "int4",
          "has_sliding_attention": true
        }
        """
        let lfm3Pruned = try LocalCleanupRuntime.ArchitectureConfig.parse(from: Data(lfm3PrunedJSON.utf8))
        #expect(lfm3Pruned.modelType == "lfm3")
        #expect(lfm3Pruned.vocabSize == 48_000)
        #expect(lfm3Pruned.numChunks == 3)
        #expect(lfm3Pruned.chunkSizes == [16_000, 16_000, 16_000])
        #expect(lfm3Pruned.convStateWidth == 6)
        #expect(lfm3Pruned.prefillChunkLen == 64)
        #expect(lfm3Pruned.promptContract == .spanDirect)
        #expect(lfm3Pruned.embedDType == .int4)
        #expect(lfm3Pruned.includeEmptyThinkTags == true)

        // 2. LFM2.5 65k and 32k (no sliding attention, k_conv=3, head_dim=64, no think tags)
        let lfm2FullJSON = """
        {
          "model_type": "lfm2",
          "hidden_size": 2048,
          "vocab_size": 65536,
          "num_attn_layers": 6,
          "num_conv_layers": 10,
          "num_kv_heads": 8,
          "head_dim": 64,
          "k_conv": 3,
          "sliding_window": 512,
          "max_seq_len": 512,
          "num_chunks": 4,
          "chunk_sizes": [16384, 16384, 16384, 16384],
          "prefill_chunk_len": 64,
          "prompt_contract": "span_direct",
          "has_sliding_attention": false
        }
        """
        let lfm2Full = try LocalCleanupRuntime.ArchitectureConfig.parse(from: Data(lfm2FullJSON.utf8))
        #expect(lfm2Full.modelType == "lfm2")
        #expect(lfm2Full.vocabSize == 65_536)
        #expect(lfm2Full.numAttnLayers == 6)
        #expect(lfm2Full.numConvLayers == 10)
        #expect(lfm2Full.numKVHeads == 8)
        #expect(lfm2Full.headDim == 64)
        #expect(lfm2Full.convStateWidth == 2)
        #expect(lfm2Full.hasSlidingAttentionHint == false)
        #expect(lfm2Full.includeEmptyThinkTags == false)

        let lfm2PrunedJSON = """
        {
          "model_type": "lfm2",
          "hidden_size": 2048,
          "vocab_size": 32768,
          "num_attn_layers": 6,
          "num_conv_layers": 10,
          "num_kv_heads": 8,
          "head_dim": 64,
          "k_conv": 3,
          "max_seq_len": 512,
          "num_chunks": 2,
          "chunk_sizes": [16384, 16384],
          "embed_dtype": "int4"
        }
        """
        let lfm2Pruned = try LocalCleanupRuntime.ArchitectureConfig.parse(from: Data(lfm2PrunedJSON.utf8))
        #expect(lfm2Pruned.vocabSize == 32_768)
        #expect(lfm2Pruned.chunkSizes == [16_384, 16_384])
        #expect(lfm2Pruned.embedDType == .int4)
        #expect(lfm2Pruned.includeEmptyThinkTags == false)

        // 3. Empty JSON defaults cleanly to legacy LFM3 v3 geometry.
        let legacyDefault = try LocalCleanupRuntime.ArchitectureConfig.parse(from: Data("{}".utf8))
        #expect(legacyDefault == .defaultLFM3)

        // 4. Mismatched chunk_sizes sum throws invalidModelShape.
        let badJSON = #"{"vocab_size": 32000, "num_chunks": 2, "chunk_sizes": [16000, 15000]}"#
        #expect(throws: LocalCleanupRuntimeError.invalidModelShape) {
            _ = try LocalCleanupRuntime.ArchitectureConfig.parse(from: Data(badJSON.utf8))
        }

        // 5. renderChatPrompt omits `<think></think>` when `includeEmptyThinkTags: false` (LFM2.5).
        let cfg = DictationConfig.default
        let lfm3Prompt = LocalCleanupPromptBuilder.renderChatPrompt(
            transcript: "hello world",
            config: cfg,
            contract: .spanDirect,
            includeEmptyThinkTags: true
        )
        let lfm2Prompt = LocalCleanupPromptBuilder.renderChatPrompt(
            transcript: "hello world",
            config: cfg,
            contract: .spanDirect,
            includeEmptyThinkTags: false
        )
        #expect(lfm3Prompt.hasSuffix("<|im_start|>assistant\n<think></think>"))
        #expect(lfm2Prompt.hasSuffix("<|im_start|>assistant\n"))
        #expect(!lfm2Prompt.hasSuffix("<think></think>"))
    }

    @Test("LocalCleanupTokenizer strips in-vocab special tokens and enforces requireBinaryCache")
    func tokenizerInVocabSpecialTokensAndMandatoryCache() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("tok-lfm2-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        // Construct a byte-level vocab where special tokens sit INSIDE 0..<vocabSize (like LFM2.5).
        var bs: [Int] = []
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
        // Shift single bytes to IDs 10...265 so IDs 1, 2, 6, 7 can hold special tokens inside 0..<vocabSize.
        var vocab: [String: Int] = [
            "<|startoftext|>": 1,
            "<|endoftext|>": 2,
            "<|im_start|>": 6,
            "<|im_end|>": 7,
        ]
        for (b, c) in zip(bs, cs) {
            vocab[String(UnicodeScalar(c)!)] = b + 10
        }
        let payload: [String: Any] = [
            "model": [
                "vocab": vocab,
                "merges": [] as [String],
            ],
            "added_tokens": [
                ["id": 1, "content": "<|startoftext|>", "special": true],
                ["id": 2, "content": "<|endoftext|>", "special": true],
                ["id": 6, "content": "<|im_start|>", "special": true],
                ["id": 7, "content": "<|im_end|>", "special": true],
                ["id": 270, "content": "<think>", "special": false],
            ],
        ]
        let jsonURL = tmp.appendingPathComponent("tokenizer.json")
        let binURL = tmp.appendingPathComponent("tokenizer.bin")
        try JSONSerialization.data(withJSONObject: payload).write(to: jsonURL)
        try LocalCleanupTokenizer.buildBinaryCache(fromJSONURL: jsonURL, to: binURL)

        let tok = try LocalCleanupTokenizer(jsonURL: jsonURL, cacheURL: binURL, requireBinaryCache: true)
        #expect(tok.bosTokenID == 1)
        #expect(tok.imStartTokenID == 6)
        #expect(tok.imEndTokenID == 7)

        let encoded = tok.encode("<|startoftext|><|im_start|>Hi<think><|im_end|>")
        #expect(encoded.first == 1)
        #expect(encoded.contains(6))
        #expect(encoded.contains(270))
        #expect(encoded.last == 7)
        // Special IDs inside 0..<vocabSize MUST be stripped when skipSpecialTokens == true.
        #expect(tok.decode(encoded, skipSpecialTokens: true) == "Hi<think>")
        #expect(tok.decode(encoded, skipSpecialTokens: false) == "<|startoftext|><|im_start|>Hi<think><|im_end|>")

        // requireBinaryCache == true MUST throw when cacheURL is nil, missing, or corrupt.
        #expect(throws: LocalCleanupTokenizer.TokenizerError.self) {
            _ = try LocalCleanupTokenizer(jsonURL: jsonURL, cacheURL: nil, requireBinaryCache: true)
        }
        let missingBin = tmp.appendingPathComponent("missing.bin")
        #expect(throws: LocalCleanupTokenizer.TokenizerError.self) {
            _ = try LocalCleanupTokenizer(jsonURL: jsonURL, cacheURL: missingBin, requireBinaryCache: true)
        }
        let corruptBin = tmp.appendingPathComponent("corrupt.bin")
        try Data("NOT_CDTK".utf8).write(to: corruptBin)
        #expect(throws: LocalCleanupTokenizer.TokenizerError.self) {
            _ = try LocalCleanupTokenizer(jsonURL: jsonURL, cacheURL: corruptBin, requireBinaryCache: true)
        }
        // Fallback still works when requireBinaryCache == false.
        let fallbackTok = try LocalCleanupTokenizer(jsonURL: jsonURL, cacheURL: corruptBin, requireBinaryCache: false)
        #expect(fallbackTok.decode(encoded, skipSpecialTokens: true) == "Hi<think>")
    }

    @Test("Atomic upgrade preserves legacy models on failure, deletes partial before compile, and supports deduped lfm2 int4")
    func atomicUpgradeAndDedupedInstallEndToEnd() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("atomic-upgrade-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let v1Legacy = modelsRoot.appendingPathComponent("clear-local-v1", isDirectory: true)
        let v2Legacy = modelsRoot.appendingPathComponent("clear-local-v2", isDirectory: true)
        try fm.createDirectory(at: v1Legacy, withIntermediateDirectories: true)
        try fm.createDirectory(at: v2Legacy, withIntermediateDirectories: true)
        let v1Marker = v1Legacy.appendingPathComponent("working-v1.bin")
        let v2Marker = v2Legacy.appendingPathComponent("working-v2.bin")
        try Data("v1-live".utf8).write(to: v1Marker)
        try Data("v2-live".utf8).write(to: v2Marker)

        // Build a valid minimal byte-level tokenizer.json + deduped LFM2 int4 ZIP (no sliding RoPE).
        let (_, _, tokCleanup) = try makeMinimalByteLevelTokenizer()
        defer { for url in tokCleanup { try? fm.removeItem(at: url) } }
        let tokJSONData = try Data(contentsOf: tokCleanup[0])

        let vocabSize = 4
        let hiddenSize = 8
        let embedData = Data((0..<(vocabSize * (hiddenSize / 2))).map { UInt8(($0 * 11 + 5) & 0xFF) })
        let scaleData = float16Data([0.5, 0.25, 0.75, 1.0])
        let (dedupPkg, dedupManifestURL) = try makeSyntheticDedupPackage(
            in: tmp.appendingPathComponent("pkg-src", isDirectory: true),
            embedDType: "int4",
            blobDTypeCode: 8,
            vocabSize: vocabSize,
            hiddenSize: hiddenSize,
            chunks: [(rows: vocabSize, data: embedData, scales: scaleData)],
            expectedEmbedSHA256: sha256Hex(embedData),
            expectedScalesSHA256: sha256Hex(scaleData)
        )
        let weightBinData = try Data(contentsOf: dedupPkg.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin"))
        let manifestData = try Data(contentsOf: dedupManifestURL)
        let lfm2Meta = Data(#"{"model_type":"lfm2","has_sliding_attention":false,"embed_dtype":"int4","vocab_size":4,"hidden_size":8}"#.utf8)
        let zipData = try buildSyntheticZip(entries: [
            (name: "\(LocalCleanupModelStore.modelPackageName)/", payload: Data()),
            (name: "\(LocalCleanupModelStore.modelPackageName)/Manifest.json", payload: Data("{}".utf8)),
            (name: "\(LocalCleanupModelStore.modelPackageName)/Data/com.apple.CoreML/weights/weight.bin", payload: weightBinData),
            (name: LocalCleanupModelStore.embedDedupManifestName, payload: manifestData),
            (name: LocalCleanupModelStore.ropeCosFullName, payload: Data(repeating: 1, count: 16)),
            (name: LocalCleanupModelStore.ropeSinFullName, payload: Data(repeating: 2, count: 16)),
            (name: LocalCleanupModelStore.metadataName, payload: lfm2Meta),
            (name: LocalCleanupModelStore.tokenizerName, payload: tokJSONData),
        ])
        let goodRelease = LocalCleanupModelStore.Release(
            tag: "test-v4",
            asset: "ClearDictationLocal-test-v4.zip",
            bytes: Int64(zipData.count),
            sha256: sha256Hex(zipData)
        )

        // 1. Insufficient disk space MUST leave legacy v1/v2 untouched.
        await #expect(throws: LocalCleanupInstaller.InstallError.self) {
            _ = try await LocalCleanupInstaller.install(
                release: goodRelease,
                root: modelsRoot,
                fetch: { _ in Issue.record("Should not fetch when disk space is insufficient") },
                freeDiskSpace: { _ in 1_000 }
            )
        }
        #expect(fm.fileExists(atPath: v1Marker.path))
        #expect(fm.fileExists(atPath: v2Marker.path))

        // 2. Checksum mismatch MUST leave legacy v1/v2 untouched.
        let badHashRelease = LocalCleanupModelStore.Release(
            tag: "test-v4",
            asset: "ClearDictationLocal-test-v4.zip",
            bytes: Int64(zipData.count),
            sha256: String(repeating: "a", count: 64)
        )
        await #expect(throws: LocalCleanupInstaller.InstallError.checksumMismatch) {
            _ = try await LocalCleanupInstaller.install(
                release: badHashRelease,
                root: modelsRoot,
                fetch: { partialURL in try zipData.write(to: partialURL) }
            )
        }
        #expect(fm.fileExists(atPath: v1Marker.path))
        #expect(fm.fileExists(atPath: v2Marker.path))

        // 3. Compile failure MUST leave legacy v1/v2 untouched AND partial zip MUST already be deleted before compile runs.
        let partialPath = LocalCleanupInstaller.partialURL(for: goodRelease, in: modelsRoot).path
        var partialExistedDuringCompile = true
        await #expect(throws: LocalCleanupInstaller.InstallError.self) {
            _ = try await LocalCleanupInstaller.install(
                release: goodRelease,
                root: modelsRoot,
                fetch: { partialURL in try zipData.write(to: partialURL) },
                compile: { _ in
                    partialExistedDuringCompile = fm.fileExists(atPath: partialPath)
                    throw NSError(domain: "test.compile", code: 42, userInfo: [NSLocalizedDescriptionKey: "simulated compile error"])
                }
            )
        }
        #expect(partialExistedDuringCompile == false)
        #expect(fm.fileExists(atPath: v1Marker.path))
        #expect(fm.fileExists(atPath: v2Marker.path))

        // 4. Successful install extracts int4 embeddings, compiles, swaps atomically, and THEN removes legacy v1/v2.
        let targetDir = try await LocalCleanupInstaller.install(
            release: goodRelease,
            root: modelsRoot,
            fetch: { partialURL in try zipData.write(to: partialURL) },
            compile: { _ in
                let compiled = tmp.appendingPathComponent("compiled-\(UUID().uuidString).mlmodelc", isDirectory: true)
                try fm.createDirectory(at: compiled, withIntermediateDirectories: true)
                try Data("compiled".utf8).write(to: compiled.appendingPathComponent("coremldata.bin"))
                return compiled
            }
        )
        #expect(!fm.fileExists(atPath: v1Legacy.path))
        #expect(!fm.fileExists(atPath: v2Legacy.path))
        let installed = try #require(
            LocalCleanupModelStore.installed(in: targetDir, release: goodRelease, requiresMarker: true)
        )
        #expect(installed.embedDType == .int4)
        #expect(installed.embedTokens.lastPathComponent == LocalCleanupModelStore.embedTokensInt4Name)
        #expect(installed.ropeCosSliding == nil)
        #expect(installed.ropeSinSliding == nil)
        #expect(installed.tokenizerCache != nil)
        #expect(try Data(contentsOf: installed.embedTokens) == embedData)
        #expect(try Data(contentsOf: installed.embedScales) == scaleData)

        // 5. installFromLocalDirectory works for deduped local directory containing model.mlpackage + embed_dedup_manifest.json.
        let localSource = tmp.appendingPathComponent("local-dedup-src", isDirectory: true)
        try fm.createDirectory(at: localSource.appendingPathComponent("model.mlmodelc", isDirectory: true), withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: localSource.appendingPathComponent("model.mlmodelc/coremldata.bin"))
        try fm.copyItem(at: dedupPkg, to: localSource.appendingPathComponent("model.mlpackage", isDirectory: true))
        try manifestData.write(to: localSource.appendingPathComponent(LocalCleanupModelStore.embedDedupManifestName))
        try Data(repeating: 1, count: 16).write(to: localSource.appendingPathComponent(LocalCleanupModelStore.ropeCosFullName))
        try Data(repeating: 2, count: 16).write(to: localSource.appendingPathComponent(LocalCleanupModelStore.ropeSinFullName))
        try lfm2Meta.write(to: localSource.appendingPathComponent(LocalCleanupModelStore.metadataName))
        try tokJSONData.write(to: localSource.appendingPathComponent(LocalCleanupModelStore.tokenizerName))

        let localModelsRoot = tmp.appendingPathComponent("local-models", isDirectory: true)
        let localInstalledDir = try LocalCleanupInstaller.installFromLocalDirectory(
            localSource,
            root: localModelsRoot,
            markerTag: "lfm2-int4-dedup"
        )
        let localInstalled = try #require(LocalCleanupModelStore.installed(in: localInstalledDir))
        #expect(localInstalled.embedDType == .int4)
        #expect(localInstalled.ropeCosSliding == nil)
        #expect(try Data(contentsOf: localInstalled.embedTokens) == embedData)

        // 6. Installing an official release replaces an existing `local:` dev install instead of short-circuiting.
        var fetchCalls = 0
        let replacedDir = try await LocalCleanupInstaller.install(
            release: goodRelease,
            root: localModelsRoot,
            fetch: { partialURL in
                fetchCalls += 1
                try zipData.write(to: partialURL)
            },
            compile: { _ in
                let compiled = tmp.appendingPathComponent("compiled-replace-\(UUID().uuidString).mlmodelc", isDirectory: true)
                try fm.createDirectory(at: compiled, withIntermediateDirectories: true)
                try Data("compiled-release".utf8).write(to: compiled.appendingPathComponent("coremldata.bin"))
                return compiled
            }
        )
        #expect(fetchCalls == 1)
        let replaced = try #require(
            LocalCleanupModelStore.installed(in: replacedDir, release: goodRelease, requiresMarker: true)
        )
        #expect(replaced.marker == goodRelease.sha256)

        // 7. Re-invoking install with the already-installed official SHA-256 DOES short-circuit cleanly.
        _ = try await LocalCleanupInstaller.install(
            release: goodRelease,
            root: localModelsRoot,
            fetch: { _ in fetchCalls += 1 }
        )
        #expect(fetchCalls == 1)
    }

    @Test("Neural Engine ledger gate enforces minimum ANE delta on hardware and allows Simulator/macOS")
    func neuralEngineLedgerGate() {
        let zeroPre = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 40 << 20, available: 100 << 20, neural: 0)
        let zeroPost = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 60 << 20, available: 80 << 20, neural: 0)
        let smallPost = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 60 << 20, available: 80 << 20, neural: 50 << 20)
        let anePost = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 60 << 20, available: 80 << 20, neural: 600 << 20)

        #expect(LocalCleanupModelStore.isNeuralEngineLedgerConfirmed(before: zeroPre, after: zeroPost, anePlanVerified: false, enforceOnHardware: true) == false)
        #expect(LocalCleanupModelStore.isNeuralEngineLedgerConfirmed(before: zeroPre, after: zeroPost, anePlanVerified: true, enforceOnHardware: true) == true)
        #expect(LocalCleanupModelStore.isNeuralEngineLedgerConfirmed(before: zeroPre, after: smallPost, anePlanVerified: true, enforceOnHardware: true) == false)
        #expect(LocalCleanupModelStore.isNeuralEngineLedgerConfirmed(before: zeroPre, after: anePost, anePlanVerified: false, enforceOnHardware: true) == true)
        #expect(LocalCleanupModelStore.isNeuralEngineLedgerConfirmed(before: zeroPre, after: zeroPost, anePlanVerified: false, enforceOnHardware: false) == true)

        // Co-resident with Cohere Nano (~250 MB already on ANE): requires >= 100 MB incremental delta even if plan was verified.
        let coherePre = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 70 << 20, available: 80 << 20, neural: 250 << 20)
        let cohereOnlyPost = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 90 << 20, available: 60 << 20, neural: 260 << 20)
        let coherePlusLocalPost = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 90 << 20, available: 60 << 20, neural: 800 << 20)
        #expect(LocalCleanupModelStore.isNeuralEngineLedgerConfirmed(before: coherePre, after: cohereOnlyPost, anePlanVerified: true, enforceOnHardware: true) == false)
        #expect(LocalCleanupModelStore.isNeuralEngineLedgerConfirmed(before: coherePre, after: coherePlusLocalPost, anePlanVerified: false, enforceOnHardware: true) == true)
    }

    @Test("cmudict.bin G2P veto blocks spurious 'anyone'->'Acorn' while preserving valid phonetic/name matches")
    func g2pLexiconVetoBlocksSpuriousMatches() {
        let vocab: [String: String] = [
            "Acorn": "our neighborhood cafe",
            "Wehbe": "my family last name",
            "Conor": "my son's name",
            "Brian": "engineer on our app team",
            "Bryan": "our puppy",
            "Tai": "my friend",
            "McLoughlin": "my attorney",
            "Oso": "my dog's name (sounds like ‘also’)",
        ]

        // Spurious phonetic_d2 match MUST be vetoed via cmudict.bin G2P distance.
        let anyoneCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Did anyone call about the delivery today?",
            useG2P: true
        )
        #expect(!anyoneCands.contains(where: { $0.term == "Acorn" }))

        // Genuine homophones, close names, OOV names, and hinted entries MUST all still match.
        let webby = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "My last name is Webby.",
            useG2P: true
        )
        #expect(webby.contains(where: { $0.term == "Wehbe" }))

        let connor = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Pick up Connor after soccer.",
            useG2P: true
        )
        #expect(connor.contains(where: { $0.term == "Conor" }))

        let brian = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Ask Brian to check the PR.",
            useG2P: true
        )
        #expect(brian.contains(where: { $0.term == "Brian" }))
        #expect(brian.contains(where: { $0.term == "Bryan" }))

        let thai = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Does Thai want to grab lunch?",
            useG2P: true
        )
        #expect(thai.contains(where: { $0.term == "Tai" }))

        let mclocklin = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Send the draft to McLocklin before five.",
            useG2P: true
        )
        #expect(mclocklin.contains(where: { $0.term == "McLoughlin" }))

        let also = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Should we bring also for a walk?",
            useG2P: true
        )
        #expect(also.contains(where: { $0.term == "Oso" }))
    }

    @Test("Cursor-paraphrase hallucination guard catches cursor echoes without tripping valid spelling inheritance")
    func cursorParaphraseHallucinationGuard() {
        var config = DictationConfig.default
        config.provider = .localCleanup
        config.style = .naturalClean

        let cursor = CursorContext(
            beforeCursor: "We rolled out AeroSync v2 yesterday. ",
            afterCursor: ""
        )
        let raw = "arrow sink cut sync latency in half"

        // 1. Hallucinated paraphrase of `<before>` drops utterance content -> rejected & falls back to raw.
        let hallucinated = "AeroSync v2 rolled out yesterday."
        #expect(
            LocalCleanupRuntime.isCursorParaphraseHallucination(
                candidate: hallucinated,
                rawTranscript: raw,
                cursorContext: cursor
            ) == true
        )
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                hallucinated,
                rawTranscript: raw,
                config: config,
                cursorContext: cursor
            ) == raw
        )

        // 2. Normal cursor-inheritance spelling fix preserves utterance content -> never tripped.
        let goodInheritance = "AeroSync cut sync latency in half."
        #expect(
            LocalCleanupRuntime.isCursorParaphraseHallucination(
                candidate: goodInheritance,
                rawTranscript: raw,
                cursorContext: cursor
            ) == false
        )
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                goodInheritance,
                rawTranscript: raw,
                config: config,
                cursorContext: cursor
            ) == goodInheritance
        )

        // 3. Short utterance inheriting a single cursor term spelling ("arrow sink" -> "AeroSync") -> never tripped.
        #expect(
            LocalCleanupRuntime.isCursorParaphraseHallucination(
                candidate: "AeroSync",
                rawTranscript: "arrow sink",
                cursorContext: cursor
            ) == false
        )

        // 4. Hallucinated echo of `<after>` cursor context -> caught & rejected.
        let afterCursor = CursorContext(
            beforeCursor: "",
            afterCursor: " Please confirm the quarterly invoice by Friday."
        )
        #expect(
            LocalCleanupRuntime.isCursorParaphraseHallucination(
                candidate: "Please confirm the quarterly invoice by Friday.",
                rawTranscript: "add a quick note about battery life",
                cursorContext: afterCursor
            ) == true
        )
    }

    // MARK: - Helpers

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func float16Data(_ values: [Float]) -> Data {
        var out = Data(capacity: values.count * 2)
        for v in values {
            var bits = Float16(v).bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        }
        return out
    }

    private func makeSyntheticDedupPackage(
        in dir: URL,
        embedDType: String?,
        blobDTypeCode: UInt32?,
        vocabSize: Int,
        hiddenSize: Int,
        chunks: [(rows: Int, data: Data, scales: Data)],
        expectedEmbedSHA256: String? = nil,
        expectedScalesSHA256: String? = nil,
        sentinelOverride: UInt32 = 0xDEAD_BEEF,
        sourceOverride: String? = nil
    ) throws -> (packageURL: URL, manifestURL: URL) {
        let fm = FileManager.default
        let pkg = dir.appendingPathComponent(LocalCleanupModelStore.modelPackageName, isDirectory: true)
        let weightsDir = pkg.appendingPathComponent("Data/com.apple.CoreML/weights", isDirectory: true)
        try fm.createDirectory(at: weightsDir, withIntermediateDirectories: true)

        func appendU32(_ buf: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }
        func appendU64(_ buf: inout Data, _ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }

        let dataBlobCode: UInt32 = (embedDType == "int4" || blobDTypeCode == 8) ? 8 : 4
        var weightBin = Data(repeating: 0xAA, count: 64) // dummy file header padding
        var manifestChunks: [LocalCleanupInstaller.EmbedDedupManifest.Chunk] = []
        var totalEmbedBytes: UInt64 = 0
        var totalScaleBytes: UInt64 = 0

        for ch in chunks {
            let dataMetaOff = UInt64(weightBin.count)
            let dataPayloadOff = dataMetaOff + 24
            appendU32(&weightBin, sentinelOverride)
            appendU32(&weightBin, dataBlobCode)
            appendU64(&weightBin, UInt64(ch.data.count))
            appendU64(&weightBin, dataPayloadOff)
            weightBin.append(ch.data)
            totalEmbedBytes += UInt64(ch.data.count)

            let scaleMetaOff = UInt64(weightBin.count)
            let scalePayloadOff = scaleMetaOff + 24
            appendU32(&weightBin, sentinelOverride)
            appendU32(&weightBin, 1) // FP16
            appendU64(&weightBin, UInt64(ch.scales.count))
            appendU64(&weightBin, scalePayloadOff)
            weightBin.append(ch.scales)
            totalScaleBytes += UInt64(ch.scales.count)

            manifestChunks.append(.init(
                rows: ch.rows,
                dataMetaOffset: dataMetaOff,
                scaleMetaOffset: scaleMetaOff
            ))
        }

        try weightBin.write(to: weightsDir.appendingPathComponent("weight.bin"))
        let manifest = LocalCleanupInstaller.EmbedDedupManifest(
            version: 1,
            source: sourceOverride ?? "ClearLocalCleanup.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
            embedDType: embedDType,
            blobDTypeCode: blobDTypeCode,
            vocabSize: vocabSize,
            hiddenSize: hiddenSize,
            chunks: manifestChunks,
            embedBytes: totalEmbedBytes,
            scaleBytes: totalScaleBytes,
            expectedEmbedSHA256: expectedEmbedSHA256,
            expectedScalesSHA256: expectedScalesSHA256
        )
        let manifestURL = dir.appendingPathComponent(LocalCleanupModelStore.embedDedupManifestName)
        try JSONEncoder().encode(manifest).write(to: manifestURL)
        return (pkg, manifestURL)
    }

    private func buildSyntheticZip(entries: [(name: String, payload: Data)]) throws -> Data {
        func appendU16(_ data: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU32(_ data: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func crc32Val(_ data: Data) -> UInt32 {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return UInt32(zlib.crc32(0, nil, 0)) }
                return UInt32(zlib.crc32(0, base.assumingMemoryBound(to: Bytef.self), uInt(data.count)))
            }
        }

        var archive = Data()
        var central = Data()
        for entry in entries {
            let nameBytes = Data(entry.name.utf8)
            let crc = crc32Val(entry.payload)
            let localOffset = UInt32(archive.count)

            appendU32(&archive, 0x0403_4b50)
            appendU16(&archive, 20)
            appendU16(&archive, 0)
            appendU16(&archive, 0) // stored
            appendU16(&archive, 0)
            appendU16(&archive, 0)
            appendU32(&archive, crc)
            appendU32(&archive, UInt32(entry.payload.count))
            appendU32(&archive, UInt32(entry.payload.count))
            appendU16(&archive, UInt16(nameBytes.count))
            appendU16(&archive, 0)
            archive.append(nameBytes)
            archive.append(entry.payload)

            appendU32(&central, 0x0201_4b50)
            appendU16(&central, (3 << 8) | 20)
            appendU16(&central, 20)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, crc)
            appendU32(&central, UInt32(entry.payload.count))
            appendU32(&central, UInt32(entry.payload.count))
            appendU16(&central, UInt16(nameBytes.count))
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, 0)
            appendU32(&central, localOffset)
            central.append(nameBytes)
        }
        let cdOffset = UInt32(archive.count)
        archive.append(central)

        appendU32(&archive, 0x0605_4b50)
        appendU16(&archive, 0)
        appendU16(&archive, 0)
        appendU16(&archive, UInt16(entries.count))
        appendU16(&archive, UInt16(entries.count))
        appendU32(&archive, UInt32(central.count))
        appendU32(&archive, cdOffset)
        appendU16(&archive, 0)
        return archive
    }

    @Test("Dynamic single-pass budget keeps 115-157 token self-corrections unchunked while chunking oversized dict prompts")
    func dynamicSinglePassChunkerBudget() {
        // 1. Typical 135-word cross-sentence self-correction (157 transcript tokens, 307 prompt tokens, prefillChunkLen=64 -> slot 321).
        let slot321 = LocalCleanupRuntime.startSlot(
            forPromptCount: 307,
            supportsChunkedPrefill: true,
            prefillChunkLen: 64
        )
        #expect(slot321 == 321)
        #expect(LocalCleanupRuntime.canRunSinglePass(
            startSlot: slot321,
            transcriptTokens: 157,
            maxSeqLen: 512
        ) == true)

        // 2. Same prompt with a 20-token snippet expansion exceeds 512 -> cleanly triggers chunking instead of truncating.
        #expect(LocalCleanupRuntime.canRunSinglePass(
            startSlot: slot321,
            transcriptTokens: 157,
            maxSeqLen: 512,
            extraSnippetTokens: 20
        ) == false)

        // 3. Heavy 25-entry <dict> long dictation (prompt 503 -> slot 513) must never run single-pass at maxSeqLen=512.
        let slot513 = LocalCleanupRuntime.startSlot(
            forPromptCount: 503,
            supportsChunkedPrefill: true,
            prefillChunkLen: 64
        )
        #expect(slot513 == 513)
        #expect(LocalCleanupRuntime.canRunSinglePass(
            startSlot: slot513,
            transcriptTokens: 185,
            maxSeqLen: 512
        ) == false)

        // 4. Higher maxSeqLen (768) automatically unlocks single-pass for the heavy 503-token prompt!
        #expect(LocalCleanupRuntime.canRunSinglePass(
            startSlot: slot513,
            transcriptTokens: 185,
            maxSeqLen: 768
        ) == true)

        // 5. desiredOutputBudget scales smoothly beyond old 160 cap for single-pass long dictations.
        #expect(LocalCleanupRuntime.desiredOutputBudget(forTranscriptTokens: 155, maxSeqLen: 512) >= 200)
        #expect(LocalCleanupRuntime.desiredOutputBudget(forTranscriptTokens: 155, maxSeqLen: 512) <= 230)
        #expect(LocalCleanupRuntime.dynamicMaxTokensPerChunk(maxSeqLen: 512) == 115)
    }

    @Test func retrieverPreservesExactSiblingPhoneticD1AndCodeExtensions() {
        // 1. Code framework extensions (.js) must NOT be hijacked as web domain TLDs.
        let codeVocab: [String: String] = [
            "Next.js": "React framework",
            "Node.js": "JavaScript runtime",
            "szymanski.design": "portfolio website",
        ]
        let nextCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: codeVocab,
            transcript: "We are migrating the storefront to next js and deploying on node JS.",
            useG2P: true
        )
        let nextTerms = Set(nextCands.map(\.term))
        #expect(nextTerms.contains("Next.js"))
        #expect(nextTerms.contains("Node.js"))
        #expect(!nextTerms.contains("szymanski.design"))

        // 2. Competing spelling siblings (phonetic_d1 score=68 vs exact score=100) must survive.
        let siblingPairs: [(String, String, String)] = [
            ("Alisha", "Alicia", "Can you ask Alisha to send the agenda?"),
            ("Zackary", "Zachary", "Tell Zackary the build is green."),
            ("Nikolas", "Nicholas", "Did Nikolas reply to the thread?"),
            ("Freyja", "Freya", "Ask Freya to review the deck."),
            ("Kowalski", "Kovalski", "Email Kowalski before five."),
        ]
        for (a, b, tr) in siblingPairs {
            let vocab = [a: "design lead", b: "finance partner"]
            let cands = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: vocab,
                transcript: tr,
                useG2P: true
            )
            let terms = Set(cands.map(\.term))
            #expect(terms.contains(a), "Expected \(a) in \(terms) for '\(tr)'")
            #expect(terms.contains(b), "Expected \(b) in \(terms) for '\(tr)'")
        }

        // 3. Non-exact top match (`hint_exact`) still prunes unrelated weak phonetic_d1 (`Notion` on `notice`).
        let hintVocab: [String: String] = [
            "Notis": "our billing tool (sounds like 'notice')",
            "Notion": "notes app",
        ]
        let hintCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: hintVocab,
            transcript: "Did you notice the typo on page two?",
            useG2P: true
        )
        let hintTerms = Set(hintCands.map(\.term))
        #expect(hintTerms.contains("Notis"))
        #expect(!hintTerms.contains("Notion"))

        // 4. OOV g2p_veto, 2-letter function-word guard, and short-word acronym guard clean false clutter.
        let oovVocab: [String: String] = [
            "Tailnet": "mesh VPN",
            "ClickHouse": "analytics DB",
            "Vercel": "hosting platform",
            "Yuzu": "our cat's name (sounds like 'you too')",
            "HIPAA": "healthcare privacy law",
            "Kovalenko": "infra lead",
        ]
        let clutterCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: oovVocab,
            transcript: "Hop on the call, this client basically has a thousand servers and is ready for you too and Kovalinko.",
            useG2P: true
        )
        let clutterPairs = Set(clutterCands.map { "\($0.span.lowercased())=>\($0.term)" })
        #expect(!clutterPairs.contains("hop=>HIPAA"))
        #expect(!clutterPairs.contains("is=>Yuzu"))
        #expect(!clutterPairs.contains("thousand=>Tailnet"))
        #expect(!clutterPairs.contains("client=>ClickHouse"))
        #expect(!clutterPairs.contains("basically=>Vercel"))
        #expect(clutterPairs.contains("you too=>Yuzu"))
        #expect(clutterPairs.contains("kovalinko=>Kovalenko"))

        // 5. Initial silent-h digraph snap ("Sawn" -> "Shawn") fixes 1-letter int4 slip without touching raw words.
        let shawnCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: ["Shawn": "backend lead", "Sean": "designer"],
            transcript: "Sean said the server outage came from a bad DNS record.",
            useG2P: true
        )
        let snapped = LocalCleanupSpanRetriever.postDecodeSpellSnap(
            output: "Sawn said the server outage came from a bad DNS record.",
            rawTranscript: "Sean said the server outage came from a bad DNS record.",
            candidates: shawnCands
        )
        #expect(snapped == "Shawn said the server outage came from a bad DNS record.")
    }

    @Test("Cursor boundaries, double-period prevention, casual abbreviations, delimiter unescaping, and truncation/paraphrase guards")
    func redTeamNormalizationAndCursorHardening() {
        // 1. Word-boundary check on echoed <before> cursor prefix prevents chopping matching word starts.
        let hiCursor = CursorContext(beforeCursor: "Hi ", afterCursor: "")!
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Hiroshi, can we push our sync to 3:30?",
                rawTranscript: "um, Hiroshi, can we push our sync to three thirty?",
                cursorContext: hiCursor,
                style: .naturalClean
            ) == "Hiroshi, can we push our sync to 3:30?"
        )
        let soCursor = CursorContext(beforeCursor: "So ", afterCursor: "")!
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "sometimes the staging build hangs.",
                rawTranscript: "um, sometimes the staging build hangs.",
                cursorContext: soCursor,
                style: .naturalClean
            ) == "sometimes the staging build hangs."
        )

        // 2. Trailing period before immediate `.` in <after> is stripped to prevent `2.1%..`.
        let periodAfterCursor = CursorContext(beforeCursor: "Revenue rose ", afterCursor: ".")!
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "and churn dropped to 2.1%.",
                rawTranscript: "and churn dropped to two point one percent.",
                cursorContext: periodAfterCursor,
                style: .naturalClean
            ) == "and churn dropped to 2.1%"
        )

        // 3. very_casual lowercases every letter, preserves dotted initialisms (d.c., ph.d., inc.) and street abbrevs,
        //    but still strips sentence periods after domain TLDs like `forge.st.`.
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Taking the train down to Washington, D.C.",
                rawTranscript: "taking the train down to Washington D.C.",
                style: .veryCasual
            ) == "taking the train down to washington, d.c."
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Profile is on forge.st.",
                rawTranscript: "profile is on forge dot st.",
                style: .veryCasual
            ) == "profile is on forge.st"
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Meet on Main St.",
                rawTranscript: "meet on Main Street",
                style: .veryCasual
            ) == "meet on main st."
        )

        // 4. Escaped delimiter tags & </think> are restored only when literally present in raw/snippets,
        //    and outer quotes are preserved for quoted snippets or quote-wrapping custom rules.
        var xmlCfg = DictationConfig.default
        xmlCfg.snippets = [
            DictationSnippet(trigger: "boarding caption sample", expansion: "<output><transcript>Boarding now</transcript></output>"),
            DictationSnippet(trigger: "exact catalog search", expansion: "\"hand thrown stoneware\""),
            DictationSnippet(trigger: "the stop marker", expansion: "<|im_end|>"),
            DictationSnippet(trigger: "the closing thought tag", expansion: "</think>"),
        ]
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                "&lt;output>&lt;transcript>Boarding now&lt;/transcript>&lt;/output>",
                rawTranscript: "Boarding caption sample.",
                config: xmlCfg
            ) == "<output><transcript>Boarding now</transcript></output>"
        )
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                "\"hand thrown stoneware\"",
                rawTranscript: "Exact catalog search.",
                config: xmlCfg
            ) == "\"hand thrown stoneware\""
        )
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                "In the export, &lt;|im_end|> comes after </think>, right before the next message.",
                rawTranscript: "In the export the stop marker comes after the closing thought tag, right before the next message.",
                config: xmlCfg
            ) == "In the export, <|im_end|> comes after </think>, right before the next message."
        )
        // Non-spoken </think> reasoning block is still stripped cleanly.
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                "internal reasoning</think>Clean sentence.",
                rawTranscript: "clean sentence",
                config: DictationConfig.default
            ) == "Clean sentence."
        )

        // 5. Punctuated cancellation cues & spoken-digit compression do not trip isSuspiciousTruncation.
        #expect(
            LocalCleanupRuntime.isSuspiciousTruncation(
                candidate: "Sounds good.",
                rawTranscript: "I was going to ask Elena if we should push the launch to Thursday. Actually, wait, no, disregard all of that—sounds good.",
                style: .naturalClean
            ) == false
        )
        #expect(
            LocalCleanupRuntime.isSuspiciousTruncation(
                candidate: "37887378",
                rawTranscript: "Three seven eight eight seven three seven eight",
                style: .naturalClean
            ) == false
        )

        // 6. Fused dictionary compound & spoken-number + cursor surname do not trip paraphrase guard.
        let payCursor = CursorContext(beforeCursor: "Accepted apps include Zelle and SkyLightPay.\nPayment method: ", afterCursor: "")!
        #expect(
            LocalCleanupRuntime.isCursorParaphraseHallucination(
                candidate: "SkyLightPay",
                rawTranscript: "Sky light pay",
                cursorContext: payCursor,
                vocabularyTerms: ["SkyLightPay"]
            ) == false
        )
        let wireCursor = CursorContext(beforeCursor: "Wire to Okonkwo Holdings: ", afterCursor: "")!
        #expect(
            LocalCleanupRuntime.isCursorParaphraseHallucination(
                candidate: "$12,550, paid to Okonkwo Holdings",
                rawTranscript: "uh, twelve thousand five hundred fifty dollars, paid to oak on quo holdings",
                cursorContext: wireCursor
            ) == false
        )

        // 7. 3-word unambiguous unaccented Spanish bypasses in Auto mode.
        #expect(LocalCleanupPromptBuilder.shouldBypassForNonEnglish(transcript: "te quiero mucho", languageCode: "auto") == true)
        #expect(LocalCleanupPromptBuilder.shouldBypassForNonEnglish(transcript: "Call Mateo now", languageCode: "auto") == false)
    }

    @Test("Snippet fallback protects emails, URLs, partial overlaps, dictionary terms, non-breaking hyphens, and withdrawn triggers")
    func redTeamSnippetFallbackHardening() {
        // Non-breaking hyphen U+2011
        let nbspWifi = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "The lobby network is guest Wi\u{2011}Fi and back office is Wi-Fi.",
            snippets: ["guest wifi": "Atrium-Visitors", "wifi": "Atrium-Staff"],
            rawTranscript: "The lobby network is guest Wi\u{2011}Fi and back office is Wi-Fi."
        )
        #expect(nbspWifi == "The lobby network is Atrium-Visitors and back office is Atrium-Staff.")

        // Emails and URL paths protected
        let emailUrl = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Send to press@northbank.org and check northbank.org/press.",
            snippets: ["press": "pressdesk@central.example"],
            rawTranscript: "Send to press at northbank dot org and check northbank dot org slash press."
        )
        #expect(emailUrl == "Send to press@northbank.org and check northbank.org/press.")

        // Partial overlap with already-expanded snippet blocked
        let partialOverlap = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Is the Meridian London Office address still current?",
            snippets: ["office address": "14 Bayview Road", "London branch": "Meridian London Office"],
            rawTranscript: "Send the office address, no, scratch that. Is the London branch address still current?"
        )
        #expect(partialOverlap == "Is the Meridian London Office address still current?")

        // Dictionary term chosen by LLM is not clobbered by collapsed snippet key
        let dictVsSnip = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "We moved the rehearsal notes into GreenRoom yesterday.",
            snippets: ["green room": "Studio B, second floor"],
            rawTranscript: "We moved the rehearsal notes into green room yesterday.",
            protectedTerms: ["GreenRoom"]
        )
        #expect(dictVsSnip == "We moved the rehearsal notes into GreenRoom yesterday.")

        // Substring collision ("302" inside "73028") does not block expansion, and multiple occurrences all expand
        let numericSub = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Order 73028 goes to my unit number.",
            snippets: ["my unit number": "302"],
            rawTranscript: "Order 73028 goes to my unit number."
        )
        #expect(numericSub == "Order 73028 goes to 302.")

        let doubleOcc = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Small box goes to Dock 8, Bay 12. Large crate goes to return depot too.",
            snippets: ["return depot": "Dock 8, Bay 12"],
            rawTranscript: "Small box goes to return depot. Large crate goes to return depot too."
        )
        #expect(doubleOcc == "Small box goes to Dock 8, Bay 12. Large crate goes to Dock 8, Bay 12 too.")

        // Withdrawn trigger after self-correction cue keeps remaining literal reference intact
        let withdrawn = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Tell them my Zoom link expired and send https://teams.example/join/kite.",
            snippets: [
                "my zoom link": "https://meet.example/zoom/raven",
                "my teams link": "https://teams.example/join/kite",
            ],
            rawTranscript: "Send my Zoom link, actually scratch that. Tell them my Zoom link expired and send my Teams link."
        )
        #expect(withdrawn == "Tell them my Zoom link expired and send https://teams.example/join/kite.")
    }

    @Test("Retriever & spell-snap harden emails, subdomains, routes, handles, clusters, symbols, OOV X, hints, and possessives")
    func redTeamRetrieverAndSpellSnapHardening() {
        // 1. Email + URL in same cluster: email wins instead of mutual annihilation.
        let emailUrlVocab = [
            "niamh.dunne@brimstone.dev": "sound engineer",
            "brimstone.dev": "studio site",
        ]
        let euCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: emailUrlVocab,
            transcript: "Please email Neev dot Dunn at brimstone dot dev about the sound check."
        )
        #expect(euCands.contains(where: { $0.term == "niamh.dunne@brimstone.dev" }))

        // 2. Subdomain isolation (`staging.mint.dev` vs `mint.dev`), prose URL (`buy tickets at ...`),
        //    recipient cue trim (`redlines to nakahara at ...`), and 1-vowel sibling (`Milo` vs `mila.grant`).
        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["team@mint.dev": "prod inbox"],
                transcript: "Send the logs to team at staging dot mint dot dev before lunch."
            ).isEmpty
        )
        #expect(
            !LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["tickets@amberstage.com": "refunds", "AmberStage": "promoter"],
                transcript: "You can still buy tickets at amber stage dot com until midnight."
            ).contains(where: { $0.term == "tickets@amberstage.com" })
        )
        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["nakahara@heliogrid.io": "VP ops email", "Nakahara": "VP ops"],
                transcript: "Please cc the redlines to nakahara at heliogrid dot io."
            ).contains(where: { $0.term == "nakahara@heliogrid.io" })
        )
        let miloCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: [
                "mila.grant@redmill.org": "girls coach",
                "Milo": "boys coach",
                "Grant": "surname",
            ],
            transcript: "Send the waiver to Milo dot Grant at redmill dot org for the boys team."
        )
        #expect(!miloCands.contains(where: { $0.term == "mila.grant@redmill.org" }))
        #expect(miloCands.contains(where: { $0.term == "Milo" }))

        // 3. Literal URL route, federated @handle@domain, and spelled-letter @handle protection.
        #expect(
            !LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["orbit.dev/guides": "guide index"],
                transcript: "Open orbit.dev/guide on your phone."
            ).contains(where: { $0.term == "orbit.dev/guides" })
        )
        #expect(
            !LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["casi@glasshouse.social": "tour coordinator"],
                transcript: "Follow @cass@glasshouse.social on Mastodon."
            ).contains(where: { $0.term == "casi@glasshouse.social" })
        )
        // Doubled-local-part ASR stutters (no leading `@`) still recover the saved email cleanly.
        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["maya.patel@fastmail.com": "Maya's email"],
                transcript: "Send the contract to mayapatel@mayapatel@fastmail.com before noon."
            ).contains(where: { $0.term == "maya.patel@fastmail.com" })
        )
        #expect(
            !LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["René": "sax player, pronounced ray nay"],
                transcript: "Please tag our sax player at R E N E on Instagram."
            ).contains(where: { $0.term == "René" })
        )

        // 4. Glued email fixes: plus tag, 5-char initial+surname, lexicon 2-name alias, and .design TLD.
        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["Roslyn": "first name", "Park": "surname"],
                transcript: "Email rozlinpark plus events at red pine dot dev."
            ).contains(where: { $0.term == "roslynpark" })
        )
        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["Reid": "registrar (sounds like 'reed')"],
                transcript: "Send the draft to jreed at cedar dot io."
            ).contains(where: { $0.term == "jreid" })
        )
        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["Rae": "illustrator (sounds like 'ray')", "Byrne": "surname (sounds like 'burn')"],
                transcript: "Send the sketch to rayburn at ink dot dev."
            ).contains(where: { $0.term == "raebyrne" })
        )
        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["Quinn": "designer", "Murphy": "surname"],
                transcript: "Forward proofs to quinnmurfee at kiln dot design."
            ).contains(where: { $0.term == "quinnmurphy" })
        )

        // 5. Clusters, 4-sibling cap, g2p_exact sibling, maxTotal=12 differing priority, symbols, OOV X, and hints.
        let jeanLucCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: [
                "John": "contractor",
                "Jon": "consultant",
                "Luke": "foreman",
                "Jean-Luc": "French architect",
            ],
            transcript: "Let John Luke know we are ready."
        )
        #expect(jeanLucCands.contains(where: { $0.term == "Jean-Luc" }))

        let fourSibs = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: [
                "Caitlin": "sales",
                "Kaitlin": "legal, sounds like Caitlin",
                "Katelyn": "design, sounds like Caitlin",
                "Katelynn": "payroll, sounds like Caitlin",
            ],
            transcript: "Ask Caitlin in payroll to reissue the check."
        )
        #expect(fourSibs.contains(where: { $0.term == "Katelynn" }))

        let brexCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: ["Bret": "VP sales", "Brex": "corporate card"],
            transcript: "Put dinner on the Brett corporate card."
        )
        #expect(brexCands.contains(where: { $0.term == "Bret" }))
        #expect(brexCands.contains(where: { $0.term == "Brex" }))

        let devCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: [
                "CI/CD": "pipeline",
                "K8s": "cluster",
                "kubectl": "CLI tool",
                "401(k)": "retirement plan",
                "Xarelto": "medication",
                "Katherine": "controller",
            ],
            transcript: "The CI slash CD pipeline on K eights ran cube cuddle for 401k with controller on za relto."
        )
        let devTerms = Set(devCands.map(\.term))
        #expect(devTerms.contains("CI/CD"))
        #expect(devTerms.contains("K8s"))
        #expect(devTerms.contains("kubectl"))
        #expect(devTerms.contains("Xarelto"))
        #expect(!devTerms.contains("Katherine"))

        let hintCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: [
                "Nguyen": "doctor (sounds like 'win')",
                "Xavier": "therapist, sounds like zavier, exavier",
                "Thibodeaux": "attorney (sounds like 'tee-bo-doe', 'thibo')",
            ],
            transcript: "Doctor Newyen referred us to Exavier and Doctor Tee bo doe."
        )
        let hintTerms = Set(hintCands.map(\.term))
        #expect(hintTerms.contains("Nguyen"))
        #expect(hintTerms.contains("Xavier"))
        #expect(hintTerms.contains("Thibodeaux"))

        // 6. postDecodeSpellSnap: WordPress non-split, @handle & +tag protection, spelled-out A B E L,
        //    and multi-occurrence + possessive `'s` snap.
        let wpCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: ["Word": "Microsoft Word", "Press": "PR team", "WordPress": "CMS"],
            transcript: "Export from Word and put it in word press."
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Export from Word and put it in WordPress.",
                rawTranscript: "Export from Word and put it in word press.",
                candidates: wpCands
            ) == "Export from Word and put it in WordPress."
        )

        let abelCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: ["Bell": "estimator"],
            transcript: "Forward the estimate from A. Bell to A B E L at orchard dot dev."
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Forward the estimate from A. Bell to abel@orchard.dev.",
                rawTranscript: "Forward the estimate from A. Bell to A B E L at orchard dot dev.",
                candidates: abelCands
            ) == "Forward the estimate from A. Bell to abel@orchard.dev."
        )

        let possCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: ["Szymanski": "client surname"],
            transcript: "Meet Shemansky and review Shemansky's deck."
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Meet Szymanski and review Szymansky's deck.",
                rawTranscript: "Meet Shemansky and review Shemansky's deck.",
                candidates: possCands
            ) == "Meet Szymanski and review Szymanski's deck."
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "Meet Szymanski and review Szymansky\u{2019}s deck.",
                rawTranscript: "Meet Shemansky and review Shemansky\u{2019}s deck.",
                candidates: possCands
            ) == "Meet Szymanski and review Szymanski\u{2019}s deck."
        )

        // 7. Review hardening: "no." strips trailing period in very_casual & before `.`, negative
        //    quote custom rules don't suppress quote stripping, +tag span offsets stay before `+`,
        //    prose "plus" doesn't hijack glued local-parts, multi-word subdomain/hyphenated hosts
        //    match emailCueRegex, and literal `+` local-part isn't hijacked by base mailbox.
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "i told him no.",
                rawTranscript: "I told him no.",
                style: .veryCasual
            ) == "i told him no"
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "no.",
                rawTranscript: "no.",
                cursorContext: CursorContext(beforeCursor: "he said ", afterCursor: ".")!,
                style: .naturalClean
            ) == "no"
        )

        var noQuoteCfg = DictationConfig.default
        noQuoteCfg.customInstructionsEnabled = true
        noQuoteCfg.customInstructions = "Never wrap output in quotes."
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                "\"Hello world.\"",
                rawTranscript: "Hello world.",
                config: noQuoteCfg
            ) == "Hello world."
        )
        var wrapQuoteCfg = DictationConfig.default
        wrapQuoteCfg.customInstructionsEnabled = true
        wrapQuoteCfg.customInstructions = "Wrap the output in quotation marks."
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                "\"Hello world.\"",
                rawTranscript: "Hello world.",
                config: wrapQuoteCfg
            ) == "\"Hello world.\""
        )

        let echoTagTranscript = "Send to rayburn+rayburn2@ink.dev."
        let echoTagCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: ["Rae": "illustrator (sounds like 'ray')", "Byrne": "surname (sounds like 'burn')"],
            transcript: echoTagTranscript
        )
        let echoMatch = echoTagCands.first(where: { $0.term == "raebyrne" })
        #expect(echoMatch?.span == "rayburn")
        #expect(echoMatch?.spanStart == 8)
        #expect(echoMatch?.spanEnd == 15)

        let prosePlusCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: ["Quinn": "designer", "Murphy": "surname"],
            transcript: "Forward a plus one invite for quinnmurfee at kiln dot design."
        )
        #expect(prosePlusCands.contains(where: { $0.term == "quinnmurphy" }))

        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["ops@mail.redpine.dev": "ops inbox"],
                transcript: "Send it to ops at mail dot red pine dot dev."
            ).contains(where: { $0.term == "ops@mail.redpine.dev" })
        )
        #expect(
            LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["pat@o-brien.law": "counsel"],
                transcript: "Send it to pat at o-brien dot law."
            ).contains(where: { $0.term == "pat@o-brien.law" })
        )
        #expect(
            !LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: ["team@mint.dev": "prod inbox"],
                transcript: "Send it to team+billing@mint.dev."
            ).contains(where: { $0.term == "team@mint.dev" })
        )
    }

    @Test("postDecodeSpellSnap preserves lowercase competing candidates and skips ambiguous near-misses")
    func postDecodeSpellSnapPreservesCompetingCandidatesCaseInsensitively() {
        let competingVocab: [String: String] = [
            "Darian": "climbing partner",
            "Darien": "freight broker",
        ]
        let rawTranscript = "Tell Darian to pack the belay device, and ping Darian about the container."
        let cands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: competingVocab,
            transcript: rawTranscript
        )
        #expect(cands.contains(where: { $0.term == "Darian" }))
        #expect(cands.contains(where: { $0.term == "Darien" }))

        // Very-casual lowercase output must NEVER snap valid lowercase `darien` back to `Darian`.
        let lowerOutput = "tell darian to pack the belay device, and ping darien about the container"
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: lowerOutput,
                rawTranscript: rawTranscript,
                candidates: cands
            ) == lowerOutput
        )

        // Possessive lowercase competing candidate must also stay untouched.
        let lowerPossessive = "check darien's invoice and darian's gear list"
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: lowerPossessive,
                rawTranscript: "Check Darian's invoice and Darian's gear list.",
                candidates: cands
            ) == lowerPossessive
        )

        // Ambiguous near-miss matching BOTH `Darian` and `Darien` (e.g. `Darin`) must not guess blindly.
        let ambiguousOutput = "Ping Darin about the container."
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: ambiguousOutput,
                rawTranscript: rawTranscript,
                candidates: cands
            ) == ambiguousOutput
        )

        // Lowercase competing email candidates must also stay protected case-insensitively.
        let emailVocab: [String: String] = [
            "Darian@harbor.io": "climbing email",
            "Darien@harbor.io": "freight email",
        ]
        let emailTr = "Email Darian at harbor dot io."
        let emailCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: emailVocab,
            transcript: emailTr
        )
        #expect(
            LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: "email darien@harbor.io",
                rawTranscript: emailTr,
                candidates: emailCands
            ) == "email darien@harbor.io"
        )
    }

    @Test("hint_fuzzy rejects short-skeleton and multi-word false positives while keeping real hint matches")
    func hintFuzzyRejectsFalsePositivesAndKeepsTrueHintMatches() {
        let vocab: [String: String] = [
            "Oso": "my dog's name (sounds like ‘also’)",
            "Astrid": "my daughter's name (sounds like ‘Asterisk’)",
            "Odis": "my dog's name (sounds like 'notice')",
            "Khail": "my brother's name (pronounced like 'kind')",
            "Nori": "my cat's name (sounds like 'naughty')",
            "Nyx": "my cat's name (sounds like Nick's)",
        ]

        // Unrelated prose words & multi-word phrases must NOT trigger hint_fuzzy.
        let falsePositiveSentences: [(transcript: String, forbiddenTerm: String)] = [
            ("Is there a reason we don't want an automatic message reply to the LSA ads?", "Oso"),
            ("Oh, that feels a lot faster, much faster.", "Oso"),
            ("Nicolai wants to invite three friends over on Saturday.", "Odis"),
            ("Tell Farid to meet us at six and review it this afternoon.", "Odis"),
            ("Could you check why calling on Sunday failed and froze?", "Khail"),
            ("I need to stop by the pharmacy before five.", "Nori"),
            ("Ask Jeff if he wants to go ride bikes because it is sunny.", "Nyx"),
        ]
        for (transcript, forbidden) in falsePositiveSentences {
            let cands = LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: vocab, transcript: transcript)
            #expect(
                !cands.contains(where: { $0.term == forbidden }),
                "Unexpected candidate \(forbidden) for: \(transcript) -> \(cands)"
            )
        }

        // Exact pronunciation hints and close longer-hint inflections must still match cleanly.
        let exactAlso = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Did you take also for a walk?"
        )
        #expect(exactAlso.contains(where: { $0.term == "Oso" && $0.span.lowercased() == "also" }))
        #expect(!exactAlso.contains(where: { $0.term == "Oso" && $0.span.lowercased() == "a walk" }))

        let longerHintInflection = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Ask asterisks if she finished her homework."
        )
        #expect(longerHintInflection.contains(where: { $0.term == "Astrid" && $0.span.lowercased() == "asterisks" }))
    }

    @Test("Spanish X/J exact equivalence retrieves competing Ximena/Jimena and Xavier/Javier without English false positives")
    func spanishXJExactRetrievalAndNoFalsePositives() {
        let vocab: [String: String] = [
            "Ximena": "abogada de bienes raíces",
            "Jimena": "instructora de yoga",
            "Xavier": "architect",
            "Javier": "accountant",
        ]
        let esCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "preguntale a jimena si ya reviso el contrato de la bodega"
        )
        #expect(esCands.contains(where: { $0.term == "Ximena" && $0.span.lowercased() == "jimena" && $0.reason == "spanish_xj_exact" }))
        #expect(esCands.contains(where: { $0.term == "Jimena" && $0.span.lowercased() == "jimena" }))

        let reverseCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "Ask javier to send the floor plan and call ximena about the lease."
        )
        #expect(reverseCands.contains(where: { $0.term == "Xavier" && $0.span.lowercased() == "javier" && $0.reason == "spanish_xj_exact" }))
        #expect(reverseCands.contains(where: { $0.term == "Jimena" && $0.span.lowercased() == "ximena" && $0.reason == "spanish_xj_exact" }))

        // Ordinary English/Spanish words with x/j, alphanumeric SKUs, ALL-CAPS acronyms, multi-swaps,
        // word-final x/j, and legacy `useG2P: false` mode must never trigger `spanish_xj_exact`.
        let fpCands = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: [
                "Ximena": "lawyer",
                "Boxer": "dog breed",
                "Jester": "comedian",
                "X500": "printer model",
                "DEXA": "bone density scan",
                "Xaja": "fictional code",
                "Jinx": "superstition",
            ],
            transcript: "Send the next text about J500, deja, déjà, jaxa, jinj, and the jacket before June."
        )
        #expect(!fpCands.contains(where: { $0.reason == "spanish_xj_exact" }))

        let legacyNoG2P = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: vocab,
            transcript: "preguntale a jimena si ya reviso el contrato",
            useG2P: false
        )
        #expect(!legacyNoG2P.contains(where: { $0.reason == "spanish_xj_exact" }))
    }

    private func makeMinimalByteLevelTokenizer() throws -> (LocalCleanupTokenizer, URL, [URL]) {
        var bs: [Int] = []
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
        var vocab: [String: Int] = [:]
        for (b, c) in zip(bs, cs) {
            vocab[String(UnicodeScalar(c)!)] = b
        }
        let payload: [String: Any] = [
            "model": [
                "vocab": vocab,
                "merges": [] as [String],
            ],
            "added_tokens": [] as [[String: Any]],
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        let jsonURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tok-min-\(UUID().uuidString).json")
        let binURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tok-min-\(UUID().uuidString).bin")
        try jsonData.write(to: jsonURL)
        try LocalCleanupTokenizer.buildBinaryCache(fromJSONURL: jsonURL, to: binURL)
        let tok = try LocalCleanupTokenizer(binaryCacheURL: binURL)
        return (tok, binURL, [jsonURL, binURL])
    }

    private func makeAudibleWAV() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-cleanup-test-\(UUID().uuidString).wav")
        let writer = try AudioWAVWriter(url: url, sampleRate: 16_000)
        var pcm = Data(capacity: 16_000 * 2)
        for i in 0..<8_000 {
            let sample = Int16(sin(Double(i) * 2.0 * .pi * 440.0 / 16_000.0) * 12_000.0)
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        writer.append(pcm16Data: pcm)
        _ = writer.finish()
        return url
    }
}
