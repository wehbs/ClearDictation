import Testing
@testable import ClearDictationKit

@Suite("Very casual styling keeps snippets exact")
struct VeryCasualStylerTests {
    private func styler(_ snippets: [String: String], _ raw: String) -> VeryCasualStyler {
        VeryCasualStyler(snippets: snippets, rawTranscript: raw)
    }

    @Test("Saved text is exact however the model cased, spaced or quoted it", arguments: [
        ("The code is ABcXyZ, Tell Helen.", "door code", "ABcXyZ", "the code is ABcXyZ, tell helen"),
        ("the code is abcxyz", "door code", "ABcXyZ", "the code is ABcXyZ"),
        ("Write Foo.Bar@gmail.com.", "my email", "Foo.Bar@Gmail.com", "write Foo.Bar@Gmail.com"),
        ("See you, it’s rowan’s place.", "sign off", "It's Rowan's place", "see you, It's Rowan's place"),
        ("Thanks. Rowan Operations", "sign off", "Rowan\nOperations", "thanks. Rowan\nOperations"),
        ("It's ABcXyZs And XABcXyZ.", "door code", "ABcXyZ", "it's abcxyzs and xabcxyz"),
    ])
    func exact(model: String, trigger: String, saved: String, expected: String) {
        #expect(styler([trigger: saved], "use \(trigger)").finish(model) == expected)
    }

    @Test("A saved final period stays, and one the model added after a snippet goes")
    func periods() {
        let note = styler(["parking note": "Use Gate 4."], "parking note")
        #expect(note.finish("use gate 4") == "Use Gate 4.")
        #expect(note.finish("Use Gate 4.") == "Use Gate 4.")
        #expect(note.finish("Use Gate 4, please.") == "Use Gate 4, please")
        #expect(styler(["home": "18 Juniper Ln"], "home").finish("At 18 Juniper Ln.") == "at 18 Juniper Ln")
    }

    @Test("Words the speaker said themselves stay lowercase")
    func spokenWords() {
        let us = styler(["united states": "US"], "call us from the united states")
        #expect(us.finish("Call us from the US.") == "call us from the US")
        #expect(us.finish("call us from the us") == "call us from the US")
        #expect(us.finish("call from the us") == "call from the us")
        #expect(styler(["united states": "US"], "call us").finish("Call us.") == "call us")
        #expect(styler(["my husband": "Will"], "will my husband come").finish("Will Will come?") == "will Will come?")
    }

    @Test("Links keep their capitals when the model rewords the rest")
    func links() {
        #expect(styler(["my room": "My Room: https://zoom.us/j/1?pwd=AbC"], "join my room")
            .finish("Join at https://zoom.us/j/1?pwd=abc.") == "join at https://zoom.us/j/1?pwd=AbC")
    }

    @Test("Live text only ever grows into the finished text")
    func live() {
        let cases: [(snippets: [String: String], raw: String, model: String, ends: String)] = [
            (["my home address": "18 Juniper Lane, Asheville"], "send it to my home address when you can",
             "Send it to 18 Juniper Lane, Asheville when you can", "send it to 18 Juniper Lane, Asheville when you can"),
            (["brb": "Be right back", "okay": "Ok"], "okay I want to be there brb thanks",
             "ok I want to be there, be right back, thanks", "Ok i want to be there, Be right back, thanks"),
            (["united states": "US"], "call us from the united states", "Call us from the US today", "call"),
            (["my office": "12 Main Street, Floor 3."], "meet at my office", "Meet at 12 Main Street, Floor 3.", "meet at"),
            ([:], "send it to Helen", "Send it to Helen", "send it to helen"),
        ]
        for item in cases {
            let styler = styler(item.snippets, item.raw)
            let final = styler.finish(item.model)
            var last = ""
            for count in 1...item.model.count {
                let live = styler.live(String(item.model.prefix(count)))
                #expect(final.hasPrefix(live), "\(live) | \(final)")
                if live.count > last.count { last = live }
            }
            #expect(last == item.ends, "\(last) | \(item.ends)")
        }
    }
}
