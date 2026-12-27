import Foundation
import Testing
@testable import ClearDictationKit

@Suite("Transcript cleanup guard")
struct TranscriptCleanupGuardTests {
    private func rejects(_ raw: String, _ output: String, _ config: DictationConfig = .default) -> Bool {
        TranscriptCleanupGuard.rejects(rawTranscript: raw, candidate: output, config: config)
    }

    @Test("Generated headings are withheld from the first character and rejected only if new", arguments: [
        "Here's the cleaned transcript:", "Here’s your cleaned-up transcript:",
        "Sure, here is the corrected sentence:", "**Cleaned transcript:**",
        "Certainly! Here’s your text:", "Aquí tienes la transcripción corregida:"
    ])
    func generatedPreambles(_ heading: String) {
        let output = heading + "\nCall me tonight."
        #expect(rejects("call me tonight", output))
        for end in output.indices {
            #expect(TranscriptCleanupGuard.shouldBuffer(String(output[...end])))
        }
        #expect(!rejects(heading.lowercased() + " call me tonight", output))
    }

    @Test("Questions and dictated answers are ordinary speech across all styles", arguments: DictationStyle.allCases)
    func legitimateDictation(_ style: DictationStyle) {
        let config = DictationConfig(style: style)
        for (raw, candidate) in [
            ("yes", "Yes."), ("sure", "Sure!"), ("here's", "Here’s"),
            ("sure here’s the invoice", "Sure, here is the invoice."),
            ("here is the cleaned transcript for review", "Here’s the cleaned transcript for review."),
            ("can we meet on friday", "Can we meet on Friday?"),
            ("yes i can help you with the invoice", "Yes, I can help you with the invoice."),
            ("cuándo vamos a cenar", "¿Cuándo vamos a cenar?")
        ] {
            #expect(!rejects(raw, candidate, config))
        }
        #expect(rejects("how does it work", "Sure! I can help explain the process and provide a detailed example for you to follow.", config))
        #expect(!rejects("please check", "Sure, I'll check.", config))
        #expect(!TranscriptCleanupGuard.shouldBuffer("Surely we can"))
    }

    @Test("Runaway growth needs both the additional characters and the growth ratio")
    func runawayBoundaries() {
        let raw = String(repeating: "x", count: 60)
        let large = String(repeating: "z", count: 360)
        #expect(rejects(raw, large))
        #expect(!rejects(raw + "x", large + "z"))
        #expect(!rejects("hi", String(repeating: "x", count: 301)))
    }

    @Test("Only actual, bounded occurrences of a spoken snippet are discounted")
    func voiceSnippets() {
        let expansion = String(repeating: "This is a long signature. ", count: 18) + "Thanks"
        let config = DictationConfig(snippets: [.init(trigger: "sign off", expansion: expansion)], style: .veryCasual)
        #expect(!rejects("sign-off", expansion, config))
        #expect(!rejects("please sign off now", "please " + expansion.lowercased() + " now", config))
        #expect(!rejects("sign off then sign off", expansion + " then " + expansion.lowercased(), config))
        let casual = DictationConfig(
            snippets: [.init(trigger: "sign off", expansion: expansion + ".")], style: .veryCasual
        )
        #expect(!rejects("sign off", expansion.lowercased(), casual))
        #expect(rejects("sign officer", expansion, config))
        #expect(rejects("sign off", expansion + " " + expansion, config))
        #expect(rejects("sign off", String(repeating: "Nonsense ", count: 50), config))
        #expect(rejects("thanks", expansion, config))
        let heading = "Here's the cleaned transcript: my notes"
        let custom = DictationConfig(snippets: [.init(trigger: "my template", expansion: heading)])
        #expect(!rejects("my template", heading, custom))
        #expect(rejects("my notes", heading, custom))
    }

    @Test("Severe truncation and unrelated short replacements preserve the original")
    func collapse() {
        let raw = "Make sure the compliance audit form is signed before we onboard the clinic next week."
        #expect(rejects(raw, "HIPAA"))
        #expect(rejects(raw, "Thank you."))
        #expect(rejects(raw, "42"))
        #expect(!rejects(raw, "Audit form signed before onboarding."))
        let long = raw + " The director also needs to review the revised contract and confirm the dates with our finance team before Friday."
        #expect(rejects(long, "Purple mountain hiking trails."))
        #expect(!rejects(long, "Director reviews revised contract."))
        let snippet = DictationConfig(snippets: [.init(trigger: "unrelated", expansion: "HIPAA")])
        #expect(rejects(raw, "HIPAA", snippet))
    }

    @Test("Legitimate shortening, formatting, and corrections survive the collapse checks")
    func legitimateCompression() {
        let raw = "I wanted to ask if you would be able to meet tomorrow morning before work"
        #expect(!rejects(raw, "Tomorrow?", .init(style: .conciseChat)))
        #expect(!rejects(raw, "Meeting", .init(customInstructions: "Use a one-word subject line.")))
        #expect(!rejects(raw, "• Meeting", .init(useBulletPoints: true)))
        #expect(!rejects("three seven eight eight seven three seven eight", "37887378", .init(numbersAsDigits: true)))
        #expect(!rejects("uno dos tres cuatro cinco seis siete ocho nueve", "123456789", .init(numbersAsDigits: true)))
        #expect(!rejects("a at b dot com all lowercase with absolutely no spaces", "a@b.com", .init(style: .polishedEmail)))
        for (spoken, final) in [
            ("send the full report to every manager today actually scratch that just say thanks", "Thanks."),
            ("send the message to the entire group tomorrow I mean Friday", "Friday."),
            ("envíale el informe a todo el equipo la semana que viene mejor mañana", "Mañana."),
            ("quiero pedir una reunión con el director el jueves perdón el viernes", "Viernes."),
            ("vamos a hacer una llamada con todo el equipo borra eso gracias", "Gracias.")
        ] {
            #expect(!rejects(spoken, final))
        }
    }
}
