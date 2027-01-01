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
        for said in ["snip-1.app", "Snip 1", "snip one dot app", "a snip"] {
            #expect(standIns("open \(said) then use wifi password").transcript == "open \(said) then use clip1.app")
        }
        #expect(standIns("a snippet with wifi password").transcript == "a snippet with snip1.app")
    }

    @Test("Saved text that ends a sentence doesn't get a second period")
    func punctuation() {
        let s = standIns("add parking note")
        #expect(s.restore("Add snip1.app.") == "Add Use the north garage.")
        #expect(s.restore("Add snip1.app, please.") == "Add Use the north garage, please.")
        #expect(s.restore("Did you get snip1.app?") == "Did you get Use the north garage?")
        let others = SnippetStandIns(
            transcript: "thanks line then company then hours", snippets: ["thanks line": "Thank you!", "company": "Acme Inc.", "hours": "9 a.m."],
            style: .naturalClean
        )
        #expect(others.restore("snip1.app, bye. Call snip2.app, at snip3.app, please.")
            == "Thank you! bye. Call Acme Inc., at 9 a.m., please.")
    }

    @Test("Saved text that looks like a trigger or stand-in is inserted as is")
    func noCascade() {
        let s = SnippetStandIns(
            transcript: "first then second",
            snippets: ["first": "second snip2.app $1", "second": "done"], style: .naturalClean
        )
        #expect(s.restore("snip1.app then snip2.app") == "second snip2.app $1 then done")
    }

    @Test("Very casual text is lowercase around snippets, which stay exactly as saved")
    func veryCasual() {
        let s = standIns("home address and calendar link and parking note", style: .veryCasual)
        #expect(s.restore("snip1.app and snip2.app and snip3.app")
            == "18 Juniper Lane, Asheville, NC 28801 and https://cal.example/Rowan/30min and Use the north garage.")
        // The saved period only goes when the speaker carries on after it.
        #expect(s.restore("see snip3.app, ok") == "see Use the north garage, ok")
        #expect(s.restore("snip3.app then home.") == "Use the north garage. then home")
    }

    @Test("Live text stops at the first snippet, however the model spells its stand-in")
    func streaming() {
        let s = standIns("please use wifi password now")
        for standIn in ["snip1.app", "Snip 1.app", "snip-1.app", "https://snip1.app", "snipe.app", "(snip1.app)", "alex@snip1.app"] {
            let full = "Please use \(standIn) now."
            for count in 1...full.count {
                #expect("Please use ".hasPrefix(s.restorePartial(String(full.prefix(count)))), "\(full.prefix(count))")
            }
            #expect(s.restorePartial(full) == "Please use")
        }
        #expect(standIns("nothing here").restorePartial("Use sn") == "Use sn")
    }

    @Test("Word swaps show live, while addresses and codes still wait")
    func liveWordSwaps() {
        let s = SnippetStandIns(
            transcript: "Okay, I tested it. Send it to my home address, okay?",
            snippets: ["okay": "ok", "my home address": "18 Juniper Lane", "door code": "ABcXyZ"], style: .veryCasual
        )
        #expect(s.transcript == "snip1.app, I tested it. Send it to snip2.app, snip1.app?")
        let model = "snip1.app, i tested it. send it to snip2.app, snip1.app?"
        let final = s.restoreFinal(model)
        #expect(final == "ok, i tested it. send it to 18 Juniper Lane, ok?")
        var last = ""
        for count in 1...model.count {
            let live = s.restorePartial(String(model.prefix(count)))
            #expect(final.hasPrefix(live) && live.hasPrefix(last), "\(live)")
            #expect(live.last?.isWhitespace != true)
            last = live
        }
        #expect(last == "ok, i tested it. send it to")
        // Nothing to take back: "okay" stays swapped. A code is still held and still withdrawn.
        #expect(s.restore("snip1.app, never mind") == "ok, never mind")
        let code = SnippetStandIns(transcript: "use door code", snippets: ["door code": "ABcXyZ"], style: .naturalClean)
        #expect(code.restorePartial("Use snip1.app for now") == "Use")
        #expect(code.restore("Use snip1.app. Scratch that.") == "Use door code. Scratch that.")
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

    @Test("A garbled stand-in falls back to the speaker's own words instead of a guess")
    func garbled() {
        #expect(standIns("use wifi password now").restoreFinal("Use snipe.app now.") == "use maple-otter-4417 now")
        #expect(standIns("Give Helen wifi password. Let me know.", style: .veryCasual).restoreFinal("give helen snipe.app. let me know")
            == "give helen maple-otter-4417. let me know")
        #expect(standIns("home address and wifi password").restoreFinal("Wifi: Sentry.app, snip1.app")
            == "18 Juniper Lane, Asheville, NC 28801 and maple-otter-4417")
    }

    @Test("Real links and withdrawn snippets are not mistaken for garbled stand-ins")
    func notGarbled() {
        #expect(standIns("calendar link, no, open notes.app").restoreFinal("Open notes.app.") == "Open notes.app.")
        #expect(standIns("calendar link, no, open notes dot app").restoreFinal("Open notes.app.") == "Open notes.app.")
        #expect(standIns("calendar link, no, open notes.app").restoreFinal("Open https://notes.app.") == "Open https://notes.app.")
        #expect(standIns("calendar link, no, open the notes app").restoreFinal("Open Notes.app.") == "Open Notes.app.")
        #expect(standIns("calendar link, no, just call").restoreFinal("Just call.") == "Just call.")
        let dictionary = SnippetStandIns(
            transcript: "calendar link, no, get clear dictation", snippets: saved, style: .naturalClean,
            vocabulary: ["ClearDictation.app": "our app"]
        )
        #expect(dictionary.restoreFinal("Get ClearDictation.app.") == "Get ClearDictation.app.")
    }

    @Test("The dictionary wins when a term contains a trigger or spells it differently")
    func dictionaryWins() {
        func standIns(_ text: String, _ vocabulary: [String: String]) -> String {
            SnippetStandIns(
                transcript: text, snippets: ["green room": "Studio B", "press": "press@desk.example"],
                style: .naturalClean, vocabulary: vocabulary
            ).transcript
        }
        #expect(standIns("put it in GreenRoom", ["GreenRoom": "notes app"]) == "put it in GreenRoom")
        #expect(standIns("put it in green room", ["GreenRoom": "notes app"]) == "put it in green room")
        #expect(standIns("put it in green room", ["Green Room": ""]) == "put it in snip1.app")
        #expect(standIns("ask Press Ganey about press", ["Press Ganey": "surveys"]) == "ask Press Ganey about snip1.app")
        #expect(standIns("meet in green room", ["Greenland": "", "Room": ""]) == "meet in snip1.app")
    }

    @Test("Triggers inside spoken addresses are left alone")
    func spokenAddresses() {
        func text(_ transcript: String) -> String {
            SnippetStandIns(
                transcript: transcript, snippets: ["press": "desk@central.example", "home address": "5 Example Street", "office": "HQ"],
                style: .naturalClean
            ).transcript
        }
        for said in [
            "send to press at northbank dot org", "send to press at northbank.org", "send to press dot team at northbank dot co dot uk",
            "see northbank dot org slash press", "see northbank.org slash press", "see press dot northbank dot org",
        ] { #expect(text(said) == said) }
        #expect(text("send home address at northbank dot org") == "send snip1.app at northbank dot org")
        #expect(text("office at 5.30 then press at noon") == "snip1.app at 5.30 then snip2.app at noon")
        #expect(text("press at northbank dot org and then press") == "press at northbank dot org and then snip1.app")
    }

    @Test("Text joined to a stand-in keeps its slash and its at")
    func joined() {
        let s = standIns("calendar link slash booking")
        #expect(s.restore("Use snip1.app/booking.") == "Use https://cal.example/Rowan/30min/booking.")
        #expect(s.restore("Use snip1.app/ now") == "Use https://cal.example/Rowan/30min now")
        #expect(s.restore("Ask alex@snip1.app") == "Ask alex at https://cal.example/Rowan/30min")
        let slashed = SnippetStandIns(transcript: "my site", snippets: ["my site": "https://a.example/"], style: .naturalClean)
        #expect(slashed.restore("snip1.app/booking") == "https://a.example/booking")
    }

    @Test("A snippet the text still says to drop stays as the speaker's words", arguments: [
        "Send my snip1.app. Actually scratch that, just call me.", "Text Sam my snip1.app. Never mind, just say hi.",
        "Use my snip1.app, no, actually leave that out.", "Add my snip1.app to the note. Actually no, write noon.",
        "Put snip1.app at the top. Delete that.", "Send snip1.app, no wait, just call.",
    ])
    func withdrawn(text: String) {
        let s = standIns("home address")
        #expect(s.restoreFinal(text) == text.replacingOccurrences(of: "snip1.app", with: "home address"))
    }

    @Test("Withdrawing one snippet doesn't touch the others")
    func withdrawnOnlyOne() {
        let s = standIns("home address wifi password")
        #expect(s.restore("Send snip1.app. Scratch that, send snip2.app.") == "Send home address. Scratch that, send maple-otter-4417.")
        #expect(s.restore("Never mind that. Send snip1.app. The food was good. Never mind the rest.")
            == "Never mind that. Send 18 Juniper Lane, Asheville, NC 28801. The food was good. Never mind the rest.")
        #expect(standIns("Home Address", style: .veryCasual).restore("send snip1.app, never mind") == "send home address, never mind")
    }

    @Test("A long snippet that lost its period before a comma still counts as saved text")
    func guardAcceptsTrimmedSnippet() {
        let signature = String(repeating: "Returns are free within 30 days with the original receipt. ", count: 7) + "Call us first."
        var config = DictationConfig.default
        config.provider = .localCleanup
        config.snippets = [DictationSnippet(trigger: "my signature", expansion: signature)]
        let raw = "add my signature, ok"
        let s = SnippetStandIns(transcript: raw, snippets: ["my signature": signature], style: .naturalClean)
        let text = s.restoreFinal("Add snip1.app, ok.")
        #expect(text == "Add \(signature.dropLast()), ok.")
        #expect(!TranscriptCleanupGuard.rejects(rawTranscript: raw, candidate: text, config: config))
    }

    @Test("Dictionary matching skips stand-ins but not real words")
    func dictionaryRanges() {
        let text = standIns("tell Neal to use wifi password at 2").transcript as NSString
        #expect(SnippetStandIns.ranges(in: text as String).map { text.substring(with: $0) } == ["snip1.app"])
        #expect(SnippetStandIns.ranges(in: "open notes.app and snip it").isEmpty)
    }
}
