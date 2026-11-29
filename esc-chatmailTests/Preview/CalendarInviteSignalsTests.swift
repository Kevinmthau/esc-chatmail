import XCTest
@testable import esc_chatmail

/// `CalendarInviteSignals.containsDateTimeSignal` searches for the date-and-time pattern in
/// three parts, in linear time, where one search for the whole pattern was quadratic in the
/// sender's text. It must answer as the whole pattern did: the whole pattern, searched as the
/// old code searched it (`String.range(of:options:)`), is the oracle here, compared with the
/// scan over generated text and over crafted shapes, and then the shapes that were quadratic
/// are timed. That search is Foundation's own, which on the iOS 27.0 simulator is Swift's
/// `Regex` and not ICU: `NSRegularExpression` would be the wrong oracle.
final class CalendarInviteSignalsTests: XCTestCase {
    /// The whole pattern as it was written before it was split, which the comparisons below
    /// search with. Revert-check: any change to `dateWordPattern`, `gapCharacters` or
    /// `timePattern` in `CalendarInviteSignals` fails this.
    private static let wholePattern =
        #"\b(?:mon(?:day)?|tue(?:sday)?|wed(?:nesday)?|thu(?:rsday)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?|jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)\b[\w\s,.:()\-–•]*\b\d{1,2}:\d{2}\s*(?:am|pm)\b"#

    private static func wholePatternMatches(_ text: String) -> Bool {
        text.range(of: wholePattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    func testDateTimePattern_isTheRulesSpellingAsItWas() {
        XCTAssertEqual(CalendarInviteSignals.dateTimePattern, Self.wholePattern)
    }

    // MARK: - Same answers

    /// Over 60,000 generated texts of names, times, gap and non-gap characters (half of them
    /// built as name, gap, time and meridiem with something around each), the scan answers as
    /// the whole pattern does, and enough of them match for the comparison to mean something.
    ///
    /// Revert-check, one at a time, in `CalendarInviteSignals`: `gapRunRegex` built from a class
    /// of its own instead of `gapCharacters` (one without the en dash and the bullet), and the
    /// parts compiled with `.wordBoundaryKind(.default)` instead of `.simple`.
    ///
    /// HONEST SCOPE: `<` for `<=` in `timeStart <= reach` and the run lookup's guard are
    /// equivalent mutants, not gaps: a time's first character is a digit, always inside a run,
    /// and a name's last letter is a word character, always inside one too.
    func testContainsDateTimeSignal_answersAsTheWholePattern_overGeneratedText() {
        var generator = SignalTextGenerator(seed: 0xDA7E)
        var matched = 0
        for index in 0..<60_000 {
            let text = index.isMultiple(of: 2) ? generator.next() : generator.nextDense()
            let expected = Self.wholePatternMatches(text)
            if expected { matched += 1 }
            XCTAssertEqual(CalendarInviteSignals.containsDateTimeSignal(text), expected, text.debugDescription)
        }
        XCTAssertGreaterThan(matched, 1_000)
    }

    /// Crafted shapes at the rule's edges: a name inside a longer word, a dash outside the gap
    /// characters, a mark after a name, other scripts' digits and spaces, a time that is part of
    /// a longer one, a time at the very end, case folding. Each is answered as the whole pattern
    /// answers it; a few are written out, so the rule reads here.
    ///
    /// Revert-check: the scan's run condition (`timeStart <= reach`) answered true for every
    /// name before a time (the em dash and the `!` read as matches).
    func testContainsDateTimeSignal_answersAsTheWholePattern_onCraftedShapes() {
        let shapes = [
            "Monday May 5, 2026 9:00am", "may 1:23pm", "MAY 1:23 PM", "mayor 1:23 pm", "may—1:23 pm",
            "may – 1:23 pm", "may • 1:23 pm", "sept. 12:30 PM", "SEP 9:00 AM", "Sept(12:30 pm)",
            "mon\u{301} 9:00 am", "mon 9:00 am\u{301}", "may ١٢:٣٠ pm", "may 12:30\u{00A0}pm", "may 12:30\u{2003}pm",
            "may 123:45 pm", "may 1:23:45 pm", "may 12:30pmx", "may 12:30 pm.", "may 12:30   \n  pm",
            "may\n\n12:30 pm", "may!12:30 pm", "may! 12:30 pm", "12:30 pm may", "may 12:3 pm",
            "ſep 9:00 am", "\u{212A}may 9:00 am", "_may 9:00 am", "may_ 9:00 am", "may\u{200D} 9:00 am",
            "may 😀 9:00 am", "may 9:00 a.m.", "tues 9:00 am", "tuesday9:00 am", "may 9:00 ampm",
            "",
        ]
        for text in shapes {
            XCTAssertEqual(
                CalendarInviteSignals.containsDateTimeSignal(text),
                Self.wholePatternMatches(text),
                text.debugDescription
            )
        }
        XCTAssertTrue(CalendarInviteSignals.containsDateTimeSignal("Monday May 5, 2026 9:00am"))
        XCTAssertTrue(CalendarInviteSignals.containsDateTimeSignal("may – 1:23 pm"))
        XCTAssertFalse(CalendarInviteSignals.containsDateTimeSignal("may—1:23 pm"))
        XCTAssertFalse(CalendarInviteSignals.containsDateTimeSignal("may! 12:30 pm"))
        XCTAssertFalse(CalendarInviteSignals.containsDateTimeSignal("mayor 1:23 pm"))
    }

    // MARK: - Linear

    /// The shape that made the whole pattern quadratic: 50,000 characters of month names with
    /// no time in their run, and a time after a character that ends it. The whole pattern took
    /// 55 s on it (iOS 27.0 simulator); the scan takes milliseconds.
    ///
    /// Revert-check: `containsDateTimeSignal` searching for `dateTimePattern` whole (the test
    /// takes about a minute and fails its bound).
    ///
    /// HONEST SCOPE: the bound is a time, two orders of magnitude above what the scan takes; a
    /// far slower machine could fail it without a regression.
    func testContainsDateTimeSignal_monthNamesWithNoTimeInTheirRun_isLinear() {
        let text = String(repeating: "may ", count: 12_500) + "! 12:30 pm"
        let clock = ContinuousClock()

        var answer = true
        let elapsed = clock.measure { answer = CalendarInviteSignals.containsDateTimeSignal(text) }

        XCTAssertFalse(answer)
        XCTAssertLessThan(elapsed, .seconds(1))
    }
}

/// Texts of the date-and-time rule's pieces in random order, seeded so a failure reproduces.
private struct SignalTextGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    private static let pieces: [String] = [
        "may", "May", "MAY", "mayor", "mon", "Monday", "mondays", "tue", "tues", "Tuesday", "sep", "sept", "Sept.",
        "dec", "jan", "ſep", "\u{212A}",
        "1", "9", "12", "123", "1:2", "9:00", "12:30", "1:23:45", "١٢:٣٠", "0:00", ":", "::",
        "am", "pm", "AM", "Pm", "a.m.", "ampm",
        " ", "  ", "\n", "\t", "\u{00A0}", "\u{2003}", "\u{2028}",
        ",", ".", "(", ")", "-", "–", "—", "•", "/", "!", "?", "_", "'", "\"",
        "x", "e\u{301}", "\u{301}", "\u{200D}", "😀", "\u{FF1A}",
    ]

    private static let names = ["may", "May", "MAY", "Monday", "mon", "sept", "Sept.", "ſep", "tue", "dec", "mayor"]
    private static let times = ["9:00", "12:30", "1:23:45", "١٢:٣٠", "0:00", "12:3", "123:45", "9:00\u{301}"]
    private static let meridiems = ["am", "pm", "AM", "Pm", "a.m.", "ampm", "pmx", "\u{301}pm"]
    private static let separators = [" ", "  ", "\n", "\u{00A0}", ", ", " – ", " — ", "! ", "\u{200D} ", " \u{301}"]

    mutating func next() -> String {
        let length = Int(random() % 24)
        var text = ""
        for _ in 0..<length {
            text += pick(Self.pieces)
        }
        return text
    }

    /// A name, a separator, a time, a separator and a meridiem, with a piece or two around
    /// them: most of these match, and the rest fail at one place.
    mutating func nextDense() -> String {
        var text = filler()
        text += pick(Self.names) + pick(Self.separators) + filler()
        text += pick(Self.times) + pick([" ", "", "  ", "\n"]) + pick(Self.meridiems)
        text += filler()
        return text
    }

    private mutating func filler() -> String {
        var text = ""
        for _ in 0..<Int(random() % 3) {
            text += pick(Self.pieces)
        }
        return text
    }

    private mutating func pick(_ choices: [String]) -> String {
        choices[Int(random() % UInt64(choices.count))]
    }

    /// SplitMix64.
    private mutating func random() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
