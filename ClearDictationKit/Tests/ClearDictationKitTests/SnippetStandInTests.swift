import Foundation
import Testing
@testable import ClearDictationKit

@Suite("Snippet stand-ins")
struct SnippetStandInTests {
    private let saved = [
        "home address": "18 Juniper Lane, Asheville, NC 28801",
        "calendar link": "https://cal.example/Rowan/30min",
        "parking note": "Use the north garage.",
        "wifi password": "maple-otter-4417",
        "email": "rowan@tallpine.example",
        "email signature": "Rowan, Operations",
    ]

    private func standIns(_ transcript: String, style: DictationStyle = .naturalClean) -> SnippetStandIns {
        SnippetStandIns(transcript: transcript, snippets: saved, style: style)
    }

    @Test("The model sees a stand-in, and the saved text comes back exactly")
    func roundTrip() {
        let s = standIns("um send it to home address and use the Calendar Link")
        #expect(s.transcript == "um send it to snip1.app and use the snip2.app")
        #expect(s.restore("Send it to snip1.app and use the Snip2.app.")
            == "Send it to 18 Juniper Lane, Asheville, NC 28801 and use the https://cal.example/Rowan/30min.")
    }

    @Test("Only spoken triggers are replaced")
    func onlySpokenTriggers() {
        let s = standIns("so I can update the calendar for everyone")
        #expect(s.isEmpty)
        #expect(s.transcript == "so I can update the calendar for everyone")
        #expect(s.restore("Visit snip1.app") == "Visit snip1.app")
        #expect(SnippetStandIns(transcript: "home address", snippets: [:], style: .naturalClean).isEmpty)
    }

    @Test("The longest trigger wins, repeats share a stand-in, and spoken emails are left alone")
    func matching() {
        #expect(standIns("add my email signature").restore("Add my snip1.app") == "Add my Rowan, Operations")
        #expect(standIns("the wi-fi password the wifi password").transcript == "the snip1.app the snip1.app")
        #expect(standIns("write to email@tallpine.example").isEmpty)
    }

    @Test("Small changes the model makes to a stand-in are tolerated")
    func tolerantRestore() {
        let s = standIns("use wifi password")
        for output in ["Use snip1.app", "Use Snip 1.app", "Use https://snip1.app", "Use SNIP1 . app"] {
            #expect(s.restore(output) == "Use maple-otter-4417")
        }
        #expect(s.restore("Use snip2.app, snip1.apple, parsnip1.app") == "Use snip2.app, snip1.apple, parsnip1.app")
    }

    @Test("A stand-in never collides with something the speaker said")
    func collision() {
        let s = standIns("open snip1.app then use wifi password")
        #expect(s.transcript == "open snip1.app then use clip1.app")
        #expect(s.restore("Open snip1.app, then use clip1.app.") == "Open snip1.app, then use maple-otter-4417.")
    }

    @Test("Saved text that ends a sentence doesn't get a second period")
    func punctuation() {
        let s = standIns("add parking note")
        #expect(s.restore("Add snip1.app.") == "Add Use the north garage.")
        #expect(s.restore("Add snip1.app, please.") == "Add Use the north garage., please.")
    }

    @Test("Saved text that looks like a trigger or stand-in is inserted as is")
    func noCascade() {
        let s = SnippetStandIns(
            transcript: "first then second",
            snippets: ["first": "second snip2.app $1", "second": "done"], style: .naturalClean
        )
        #expect(s.restore("snip1.app then snip2.app") == "second snip2.app $1 then done")
    }

    @Test("Very casual text stays lowercase but links keep their capitals")
    func veryCasual() {
        let s = standIns("home address and calendar link and parking note", style: .veryCasual)
        #expect(s.restore("snip1.app and snip2.app and snip3.app")
            == "18 juniper lane, asheville, nc 28801 and https://cal.example/Rowan/30min and use the north garage")
    }

    @Test("Streaming never shows a stand-in, finished or not")
    func streaming() {
        let s = standIns("use wifi password please")
        let full = "Use snip1.app please."
        for count in 1...full.count {
            let shown = s.restorePartial(String(full.prefix(count)))
            #expect(!shown.lowercased().contains("sni"), "\(shown)")
        }
        #expect(s.restorePartial("Use snip1.app pl") == "Use maple-otter-4417 pl")
        #expect(standIns("nothing here").restorePartial("Use sn") == "Use sn")
    }

    @Test("Many snippets in one dictation keep their own text")
    func manySnippets() {
        let names = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet", "kilo", "lima"]
        let s = SnippetStandIns(
            transcript: names.joined(separator: " "),
            snippets: Dictionary(uniqueKeysWithValues: names.map { ($0, "<\($0)>") }), style: .naturalClean
        )
        #expect(s.transcript.hasSuffix("snip11.app snip12.app"))
        #expect(s.restore(s.transcript) == names.map { "<\($0)>" }.joined(separator: " "))
    }

    @Test("A garbled stand-in is repaired, in order")
    func garbled() {
        #expect(standIns("use wifi password now").restoreFinal("Use snipe.app now.") == "Use maple-otter-4417 now.")
        #expect(standIns("meet at calendar link or home address").restoreFinal("Meet at Sentry.app or Sentry.app.")
            == "Meet at https://cal.example/Rowan/30min or 18 Juniper Lane, Asheville, NC 28801.")
        #expect(standIns("home address and wifi password").restoreFinal("snip1.app and snipe.app")
            == "18 Juniper Lane, Asheville, NC 28801 and maple-otter-4417")
    }

    @Test("A stand-in garbled beyond repair falls back to the speaker's own words")
    func unrepairable() {
        #expect(standIns("use wifi password now").restoreFinal("Use snipe.app or snap.app now.") == "use maple-otter-4417 now")
    }

    @Test("Real links and withdrawn snippets are not mistaken for garbled stand-ins")
    func notGarbled() {
        #expect(standIns("calendar link, no, open notes.app").restoreFinal("Open notes.app.") == "Open notes.app.")
        #expect(standIns("calendar link, no, open notes dot app").restoreFinal("Open notes.app.") == "Open notes.app.")
        #expect(standIns("calendar link, no, just call").restoreFinal("Just call.") == "Just call.")
        let dictionary = SnippetStandIns(
            transcript: "calendar link, no, get clear dictation", snippets: saved, style: .naturalClean,
            vocabulary: ["ClearDictation.app": "our app"]
        )
        #expect(dictionary.restoreFinal("Get ClearDictation.app.") == "Get ClearDictation.app.")
    }

    @Test("Dictionary matching skips stand-ins but not real words")
    func dictionaryRanges() {
        let text = standIns("tell Neal to use wifi password at 2").transcript as NSString
        #expect(SnippetStandIns.ranges(in: text as String).map { text.substring(with: $0) } == ["snip1.app"])
        #expect(SnippetStandIns.ranges(in: "open notes.app and snip it").isEmpty)
    }
}
