@testable import ClearDictationKit
import Foundation
import Testing

/// Dictionaries with thousands of terms must stay fast, bounded and accurate for anyone's vocabulary.
@Suite("Large dictionaries")
struct LargeDictionaryTests {
    /// Deterministic pronounceable names, so the suite depends on no person's or industry's word list.
    private static func syntheticNames(_ count: Int) -> [String] {
        let onsets = ["b", "br", "c", "ch", "d", "f", "g", "gr", "h", "j", "k", "l", "m", "n", "p", "r", "s", "st", "t", "v", "w", "z"]
        let vowels = ["a", "e", "i", "o", "u", "ai", "ee"]
        let codas = ["n", "l", "r", "s", "t", "m", "ck", "nd", ""]
        var names: [String] = []
        var seen = Set<String>()
        var state: UInt64 = 7
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        while names.count < count {
            let name = (0..<(1 + next(3))).map { _ in
                onsets[next(onsets.count)] + vowels[next(vowels.count)] + codas[next(codas.count)]
            }.joined().capitalized
            if name.count >= 3, seen.insert(name).inserted { names.append(name) }
        }
        return names
    }

    private static func vocabulary(_ terms: [String: String], filler: Int) -> [String: String] {
        Dictionary(uniqueKeysWithValues: syntheticNames(filler).map { ($0, "") }).merging(terms) { _, new in new }
    }

    @Test("Real corrections survive thousands of unrelated names in a long dictation")
    func correctionsSurviveCrowding() {
        let targets = [
            "Szymanski": "client", "Siobhan": "coworker", "Kubernetes": "container platform",
            "empagliflozin": "diabetes medication", "Nguyen": "attorney (sounds like 'new yen')", "Xarelto": "blood thinner",
        ]
        let transcript = """
        So I can probably get this done today, but please ask Shemansky if we still want the room on Friday. \
        Shavon said the cubernetties upgrade is going well and she will send her notes in the morning. \
        The patient should continue empaglyflozin and stop za relto before the procedure, and then we can talk \
        with Newyen about the lease and what else we need to do this week.
        """
        for filler in [0, 500, 3_000] {
            let candidates = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: Self.vocabulary(targets, filler: filler),
                transcript: transcript
            )
            let missing = Set(targets.keys).subtracting(candidates.map(\.term))
            #expect(missing.isEmpty, "Lost \(missing.sorted()) with \(filler) other terms: \(candidates.map { "\($0.span)=>\($0.term):\($0.score):\($0.reason)" })")
            #expect(candidates.count <= 12)
        }
    }

    @Test("A correctly spoken saved name is never offered only as a different name")
    func exactMatchesKeepTheirSpelling() {
        let transcript = """
        Dean already signed the contract, so please remind Heath to keep Chai away from the kitchen while Marek \
        and Tessa set up the trays, then ask Dean and Opal about the parking and tell Corbin the room is ready.
        """
        let saved = ["Dean": "broker", "Chai": "dog", "Heath": "brother", "Marek": "therapist", "Opal": "grandmother"]
        let rivals = ["Donn": "", "Dino": "", "Shai": "", "Heth": "", "Merrick": "neighbor", "Tess": "", "Corban": ""]
        for filler in [0, 500, 3_000] {
            let candidates = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: Self.vocabulary(saved.merging(rivals) { a, _ in a }, filler: filler),
                transcript: transcript
            )
            for (span, options) in Dictionary(grouping: candidates, by: \.span) where saved[span] != nil {
                #expect(options.contains { $0.term == span }, "\(span) offered only as \(options.map(\.term))")
                #expect(options.allSatisfy { $0.term == span || !$0.clue.isEmpty })
            }
        }
    }

    @Test("A crowded dictionary offers the closest name, not a stretch or a swallowed word")
    func crowdedMatchesStayClose() {
        let saved = Self.vocabulary(
            ["Siobhan": "", "Saban": "", "Rae": "", "Teri": "", "Terry": "", "Lonhyn": "", "Len": "", "Hein": "", "1Password": "", "Saoirse": "neighbor (sounds like 'seersha')"],
            filler: 3_000
        )
        func offers(_ transcript: String) -> [LocalCleanupSpanRetriever.Candidate] {
            LocalCleanupSpanRetriever.retrieveCandidates(vocabulary: saved, transcript: transcript)
        }

        // Spelled nearly the same, even though its real pronunciation is unusual.
        let spelled = offers("The new mockups from Sioban are ready, so please look at them before the call on Friday.")
        #expect(spelled.first { $0.span == "Sioban" }?.term == "Siobhan")

        // An ordinary neighboring word is not part of the name.
        let neighbor = offers("Tell Ray to look at the ray of light coming through the window before the guests arrive.")
        #expect(neighbor.contains { $0.span == "Ray" && $0.term == "Rae" })
        #expect(!neighbor.contains { $0.span == "Tell Ray" })

        // A name the speech model split in two still matches as a whole.
        let split = offers("Let me know when Lon Hin finishes painting the garage door and the fence.")
        #expect(split.contains { $0.span == "Lon Hin" && $0.term == "Lonhyn" })

        // An apostrophe doesn't make a name two words, and a "sounds like" hint counts as its sound.
        let apostrophe = offers("We moved the tax meeting, and then Sior's is coming over for dinner with the kids.")
        #expect(apostrophe.contains { $0.span == "Sior's" && $0.term == "Saoirse" })

        // A saved term said out loud in another form is not an ordinary phrase.
        let spoken = offers("Please save the new login in one password before the meeting starts and send me a note.")
        #expect(spoken.contains { $0.term == "1Password" })
    }

    @Test("Ordinary words get fewer suggestions as a dictionary grows")
    func ordinaryWordsStayQuiet() {
        let transcript = """
        I went to the store this morning to pick up some milk, bread and a few things for dinner. The line was \
        long, but I still made it home in time to cook, clean the kitchen and finish the report.
        """
        let candidates = LocalCleanupSpanRetriever.retrieveCandidates(
            vocabulary: Self.vocabulary([:], filler: 3_000), transcript: transcript
        )
        let lookAlikes = candidates.filter { $0.span == $0.span.lowercased() && $0.span != $0.term.lowercased() }
        #expect(lookAlikes.count <= 3, "\(lookAlikes.map { "\($0.span)=>\($0.term)" })")
    }

    @Test("Ruling out impossible pairs never changes a match")
    func indexIsLossless() {
        let terms = Self.syntheticNames(1_200) + [
            "AT&T", "C#", "CI/CD", "kubectl", "Ximena", "Leah", "Oso", "S&P 500", "Mary Jane", "Next.js", "HIPAA", "Rae",
        ]
        let words = Self.syntheticNames(1_400).suffix(60).map { $0.lowercased() } + [
            "a", "t", "and", "c", "sharp", "slash", "cube", "cuddle", "jimena", "lia", "also", "five", "hundred", "hippo", "ray",
        ]
        let vocabulary = Dictionary(terms.map { ($0, $0 == "Oso" ? "dog (sounds like 'also')" : "") }) { first, _ in first }
        let analyzed = LocalCleanupVocabularyIndex.terms(for: vocabulary, useG2P: true)
        for start in stride(from: 0, to: words.count - 2, by: 2) {
            let transcript = words[start..<min(start + 4, words.count)].joined(separator: " ")
            let expected = LocalCleanupSpanRetriever.scoredPairs(analyzed, transcript: transcript, usingIndex: false)
            let indexed = LocalCleanupSpanRetriever.scoredPairs(analyzed, transcript: transcript, usingIndex: true)
            #expect(indexed == expected, "Index changed matches for: \(transcript)")
        }
    }

    @Test("Cloud prompts stay bounded and keep relevant terms, in English and Spanish")
    func promptsStayBounded() throws {
        var config = DictationConfig.default
        config.vocabulary = Self.vocabulary(
            ["Szymanski": "client", "Echeverría": "abogada", "Metformina": "medicamento"], filler: 5_000
        )
        for provider in [CleanupProvider.openAIFast, .chatGPT] {
            config.provider = provider
            config.language = "en"
            #expect(!OpenAIResponsesClient.buildDeveloperPrompt(config: config).contains("Szymanski"))
            let body = try OpenAIResponsesClient.buildTextCleanupBody(transcript: "call Shemansky today", config: config)
            #expect(body.count < 40_000)
            #expect(String(decoding: body, as: UTF8.self).contains("Szymanski"))
        }

        config.provider = .applePrivateCloud
        config.language = "es"
        #expect(!ApplePrivateCloudCleaner.buildInstructions(config: config).contains("<vocabulary>\n"))
        let spanish = ApplePrivateCloudCleaner.buildUserPromptAndCandidates(
            transcript: "habla con la licenciada echeberria sobre la met formina", config: config
        ).prompt
        #expect(spanish.contains("Echeverría"))
        #expect(spanish.contains("Metformina"))
        #expect(spanish.utf8.count < 30_000)

        // Dictionaries that fit are still sent whole, exactly where they were before.
        config.vocabulary = ["Szymanski": "client", "Oso": "dog"]
        #expect(ApplePrivateCloudCleaner.buildInstructions(config: config).contains("\"Oso\":\"dog\""))
        config.provider = .openAIFast
        #expect(OpenAIResponsesClient.buildDeveloperPrompt(config: config).contains("\"Oso\":\"dog\""))
    }

    @Test("Speech hints favor terms people use over the start of the alphabet")
    func speechHintsAreUseful() {
        let small = ["Zed": "", "Ana": "", "x": ""]
        #expect(LocalCleanupVocabularyIndex.speechHints(for: small) { [] } == ["Ana", "Zed"])

        let large = Self.vocabulary(["Zwickau": "", "Zelenka": "name (sounds like 'the lanka')"], filler: 2_000)
        let hints = LocalCleanupVocabularyIndex.speechHints(for: large) { ["We visited Zwickau last week."] }
        #expect(hints.count == LocalCleanupVocabularyIndex.maxSpeechHints)
        #expect(hints.first == "Zwickau")
        #expect(hints.contains("Zelenka"))
        #expect(Set(hints.compactMap(\.first)).count > 10)
    }
}
