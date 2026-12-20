import Foundation
import Testing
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

            // Also verify G2P-enabled production retrieval preserves 100% of expected terms.
            let gotG2P = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: vec.vocabulary,
                transcript: vec.transcript,
                useG2P: true
            )
            let expTerms = Set(vec.candidates.map(\.term))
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
        let okMem = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 110 << 20, available: 60 << 20, neural: 0)
        #expect(LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: tightMem) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: okMem) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: tightMem) == true)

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

    @Test("LocalCleanupInstaller.removeLegacyVersions reclaims clear-local-v1 and clear-local-v2 without touching clear-local-v3")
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
        #expect(jsonStr.contains("\"localCleanupRelease\" : \"clear-local-v3\""))
        #expect(jsonStr.contains("\"averageMicStartMs\" : 210"))
        #expect(jsonStr.contains("\"getUserMediaMs\" : 165"))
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
        // 1. Word #0 zero-filler position invariance ("Connor" -> "Conor")
        let pos0 = try runtime.clean(
            rawTranscript: "Connor and Astrid didn't make it to school today, there was really bad weather.",
            config: realCfg
        )
        #expect(pos0.contains("Conor"))
        #expect(!pos0.contains("Connor"))
        #expect(pos0.contains("Astrid"))

        // 2. Role-collision pet hint ("also" -> "Oso", NEVER hijacked to "Conor")
        let petKids = try runtime.clean(
            rawTranscript: "Should we bring also with us to pick up the kids?",
            config: realCfg
        )
        #expect(petKids.contains("Oso"))
        #expect(!petKids.contains("Conor"))

        // 3. Dual-occurrence in one sentence (first "also" ordinary, second "also" -> "Oso")
        let dualAlso = try runtime.clean(
            rawTranscript: "I also want to bring also with us to pick up the kids.",
            config: realCfg
        )
        #expect(dualAlso.contains("also"))
        #expect(dualAlso.contains("Oso"))

        // 4. Ordinary homophone negative (MUST stay "also", never forced to "Oso")
        let ordAlso = try runtime.clean(
            rawTranscript: "I also want to pick up groceries on the way home.",
            config: realCfg
        )
        #expect(ordAlso.contains("also"))
        #expect(!ordAlso.contains("Oso"))

        // 5. Exact surname without email contamination or dropped silent 'h'
        let surnameOut = try runtime.clean(
            rawTranscript: "My name is Shamir Webby and I'm calling about the appointment.",
            config: realCfg
        )
        #expect(surnameOut.contains("Shamir Wehbe"))
        #expect(!surnameOut.contains("@"))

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

        // Direct-audio mode (`rawTranscript == nil`): when the model already expanded "my info" to
        // "contact work email", the protected already-present expansion span must STILL block
        // cascading "work email" inside it, while still expanding a separate standalone trigger.
        let postLLMDirectAudio = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Please share contact work email with the vendor.",
            snippets: snippets,
            rawTranscript: nil
        )
        #expect(postLLMDirectAudio == "Please share contact work email with the vendor.")

        let postLLMMixedDirectAudio = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: "Please share contact work email and CC work email.",
            snippets: snippets,
            rawTranscript: nil
        )
        #expect(postLLMMixedDirectAudio == "Please share contact work email and CC boss@example.com.")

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

    // MARK: - Helpers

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
