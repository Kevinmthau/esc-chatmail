import Foundation

/// The words and shapes `VerificationCodeReader` knows. To catch a sender's wording, add it here
/// with a case in `VerificationCodeReaderTests`, and never widen a name to "any word before code".
extension VerificationCodeReader {
    // MARK: - Names of a code

    /// Words only a code email uses. A card's security code is the one printed on it.
    private static let strongNames = #"(?i:\b(?:(?:sign[- ]?in|log[- ]?in|verification|(?<!\bcard )(?<!\bcard's )security|authentication|two-factor|two-step|2-step|2fa|mfa)"#
        + #"(?: (?:verification|authentication|security))? (?:pass)?code"#
        + #"|(?:one|single)[- ](?:time|use) (?:(?:verification|sign-in|login|security|authentication) )?(?:passcode|code|pin|password)|otp)\b)"#

    /// A plain "code", with nothing before it or a word that does not make it another kind:
    /// "authorization code", "sort code" and "use code SAVE20" are none.
    private static let plainNames = #"(?i:(?:^|(?<=[:;,.!?(] )|\b(?:your|this|the|that|a|new|following|confirmation|activation|temporary|unique|digit|numeric) )(?:(?:pass)?code|pin)\b(?! of\b))"#

    private static let names = "(?:" + strongNames + "|" + plainNames + ")"

    static let strongName = regex(strongNames)
    static let codeName = regex(names)
    /// "your sign-in code", "your Example login code".
    static let ownStrongName = regex(#"(?i:\byour )(?:[\w.&'-]{1,20} ){0,3}?"# + strongNames)
    /// "is your code", "This code expires in …", on the line under a code; not "Your code is in the
    /// app", under a number that is something else.
    static let openingOwnCode = regex(
        #"^(?i)(?:is (?:your|the) |(?:your|this|the) [^.!?]{0,60}?\b(?:expires?|works|is valid|is good|can only)\b)"#
    )
    static let anyCodeWord = regex(#"(?i)\b(?:(?:pass)?code|(?:one|single)[^a-z]{1,8}(?:time|use)[^a-z]{1,8}password|otp|pin)\b"#)

    // MARK: - A code's shape

    /// Digits, grouped or not; one character at a time; two equal groups with a letter in them and
    /// a hyphen between ("ABC-DEF", so "555-1234" is none); or letters and digits. Every
    /// alternative but the hyphenated pair needs a digit, so no plain word is ever a code, and
    /// "24hours" is a length of time.
    private static let groupedToken = #"\d{3}[ -]\d{3}|\d{4}[ -]\d{4}|\d{2}[ -]\d{2}[ -]\d{2}"#
        + #"|(?=(?:[A-Z] ){0,7}\d)(?:[A-Z0-9] ){3,7}[A-Z0-9]"#
        + #"|(?=[0-9-]{0,9}[A-Z])(?:[A-Z0-9]{3}-[A-Z0-9]{3}|[A-Z0-9]{4}-[A-Z0-9]{4}|[A-Z0-9]{5}-[A-Z0-9]{5})"#
    private static let token = "(?:" + groupedToken + #"|(?!\d+[a-z]+(?![A-Za-z0-9]))(?=[A-Za-z]{0,9}\d)[A-Za-z0-9]{4,8})"#

    private static let openingQuote = #"["'“‘(\[*]?"#
    private static let closingQuote = #"["'”’)\]*]?"#
    /// The end of a run: a space, the end of the line, or punctuation before either.
    private static let runEnd = #"(?=["'”’)\]*]{0,3}[.,;:!?-]?["'”’)\]*]{0,3}(?:\s|—|$))"#

    static let openingCode = regex("^(" + token + ")" + runEnd)
    /// Right after a code: one more group of it ("789", "XKTP", "c3d4", "- 1377"), or that it no
    /// longer works.
    static let furtherGroup = regex(#"^ (?:- ?)?(?:[A-Za-z0-9-]{0,8}\d[A-Za-z0-9-]{0,8}|[A-Z]{3,8})(?![A-Za-z0-9])|^"# + closingQuote + #",?(?: has| is)?(?: now)? expired\b"#)
    static let groupWord = regex(#"^(?:[A-Z0-9-]{0,8}\d[A-Z0-9-]{0,8}|[A-Z]{3,8})$"#)
    /// A run that was meant as a code: it holds a digit, or is all capitals.
    static let looksLikeACode = regex(#"\d|^[A-Z]{4,12}$"#)

    /// A line that is a code alone. Capitals and digits: "Auth0" and "23andMe" are names. A year is
    /// left out, because a footer can end in one.
    static let standalonePattern = regex(
        #"^"# + openingQuote + #"(?!(?:19|20)\d\d\b)((?:"# + groupedToken + #"|(?=[A-Z]{0,7}\d)[A-Z0-9]{4,8}))"# + closingQuote + #"\.?$"#
    )
    static let year = regex(#"^(?:19|20)\d\d$"#)
    static let lettersOnlyCode = regex(#"^[A-Z]{5,8}$"#)
    static let buttonWord = regex(#"^(?:VERIFY|CONFIRM|CONTINUE|SIGNIN|LOGIN|SUBMIT|ACTIVATE|EXPIRED|CANCEL|WELCOME|SUPPORT)$"#)

    // MARK: - Sentences that give a code

    /// The ways a sentence leads to its code, each capturing the name, the words after it, the
    /// separator and an opening quote: "code 482913", "code: 482913", then "code for Acme is 482913".
    static let announcements = [
        regex("(" + names + #")()\)?( is ?:?| ?[:-]|) ?("# + openingQuote + ")"),
        regex("(" + names + #")( (?:for|to|from|you|that|we|instead)\b[^.!?\n:,]{0,60}?)( is ?:?| ?:) ?("# + openingQuote + ")")
    ]
    /// "482913 is your sign-in code", "482913 is your code".
    static let codeThenName = regex(
        #"(?<![A-Za-z0-9$€£#./@_-])("# + token + ")" + closingQuote
            + #" (?i:is (?:your|the) )(?:(?i:(?:pass)?code\b)|(?:[^.!?\n]{0,60}? )?"# + names + ")"
    )
    /// "Use 482913 to sign in", "use code 482913 to sign in": digits alone, because "use OAuth2 to
    /// sign in" and "use code SAVE2026" read the same.
    static let useCodeToSignIn = regex(
        #"\b(?i:use|enter|type) (?i:(?:the |this )?(?:pass)?code )?"# + openingQuote + #"(\d{3}[ -]\d{3}|\d{4}[ -]\d{4}|\d{5,8})"# + closingQuote
            + #" (?i:to (?:sign|log|verify|confirm))\b"#
    )

    /// Between "code" and what follows, words that give the value to something else.
    static let otherThing = regex(#"(?i)\b(?:order|request|ticket|case|phone|call|text|sms|until|expir[a-z]{0,6}|valid|extension|ext|zip|year|reference|ref)\b"#)
    static let otherThingBeforeColon = regex(#"(?i)\b(?:ending(?: in| with)?|number|no|id|at|for (?:the |your )?(?:account|user|username|device))$"#)
    /// A sentence that names a code and gives none: a warning, or where one was sent.
    static let noAnnouncement = regex(
        #"(?i)\b(?:never|not|no|cannot|nobody|[a-z]{2,6}n't)\b|\b(?:ending in|ending with|phone|text|call|sms|expired)\b"#
    )

    static let lifetimeWord = regex(#"(?i)\b(?:expir[a-z]{0,6}|valid)\b"#)
    /// A line that names the number under it, and not a code.
    static let labelOfSomethingElse = regex(
        #"(?i)\b(?:ending(?: in| with)?|number|no|id|case|ticket|order|reference|ref|zip|phone|total|balance|amount)[.:]?$"#
    )

    // MARK: - What automated mail says

    /// "It works for 10 minutes", "expires in 5 minutes", "valid for one hour".
    static let lifetimePattern = regex(
        #"(?i)\b(?:expires?|expiring|valid|works?|good|active)\b[^.\n]{0,40}?\b(\d{1,3}|one|five|ten|fifteen|twenty|thirty|sixty)[- ]?(minutes?|mins?|hours?|hrs?)\b"#
    )
    static let numberWords = [
        "one": 1, "five": 5, "ten": 10, "fifteen": 15, "twenty": 20, "thirty": 30, "sixty": 60
    ]
    /// What else in such an email works for a while.
    static let otherOwner = regex(
        #"(?i)\b(?:links?|buttons?|team|support|offers?|sale|deal|trial|stores?|office|agents?|staff|we|we're|sessions?|invitation|tickets?|subscription|cancellation|password reset)\b"#
    )

    /// What automated mail says to someone who did not ask for the code.
    static let requestDisclaimer = regex(
        #"(?i)\b(?:did not|didn't|haven't|have not) (?:[a-z]{1,12} ){0,2}?(?:request|requested|ask|asked|try|tried|attempt|attempted|initiate|sign|log)\b"#
            + #"|\b(?:did not|didn't) make this request\b|\b(?:wasn't|was not) you\b"#
            + #"|\b(?:will|would|we'll) never (?:[a-z]{1,12} )?(?:ask|call|email)\b"#
    )
    /// Not proof of automated mail, only that a code is one to enter.
    static let instruction = regex(
        #"(?i)\b(?:enter|use|type|copy|paste|input) (?:[a-z-]{1,20} ){0,4}?(?:(?:pass)?code|pin)\b|\b(?:enter|paste|type) it\b"#
    )
    /// Of keeping it secret, which a person may write too.
    static let shareWarning = regex(#"(?i)\b(?:do not|don't|never|not) share\b|\b(?:never|not) ask\b"#)

    /// A person writing. "I didn't request this" is a button in such mail.
    static let personalWords = regex(
        #"\bI(?:'m|'ll|'ve|'d)\b|\bI (?!did\b|didn't\b|do\b|don't\b|am not\b|never\b)[a-z]{2,}"#
            + #"|(?i:\b(?:see you (?:at|on|then|there|later|tomorrow|tonight)|love you|talk soon|call me|let me know|thanks so much|lol|mum|mom|dad|xoxo)\b)"#
    )

    static let signInWords = regex(#"(?i)\b(?:sign(?:ing)?[- ]?in|log(?:ging)?[- ]?in)\b"#)
    static let identityWords = regex(
        #"(?i)\b(?:sign(?:ing)?[- ]?in|log(?:ging)?[- ]?in|verify|verifying|verification|authenticate|confirm your (?:email|identity|account|address))\b"#
    )

    /// Mail whose own content matters more than a code in it. Booking.com also sends sign-in codes.
    static let bookingOrOffer = regex(
        #"(?i)\b(?:reservation|booking(?!\.com)|itinerary|check-?in|flight|promo|promotion|coupon|discount|checkout|voucher|gift card|redeem|order (?:number|no|id)|tracking)\b|% off\b|[$£€]\d{1,4} off\b"#
    )
    /// And for a plain "code", mail about money or a parcel.
    static let purchase = regex(#"(?i)\b(?:receipt|purchase|paid|payment|invoice|refund|shipped|shipping|delivery|pickup)\b"#)

    /// A meeting's passcode belongs to its invitation.
    static let meeting = regex(
        #"(?i)\bmeeting id\b|\bwebinar\b|\bjoin (?:zoom|the meeting|meeting|with google meet)\b|\bdial[- ]in\b|\bconference id\b"#
    )

    /// Up to the next space.
    static let webAddress = regex(#"(?i)\b(?:https?://|www\.)\S+"#)

    static let titledPhrases: [(pattern: NSRegularExpression?, title: String)] = [
        (regex(#"(?i)\bsign[- ]?in (?:verification )?(?:pass)?code\b"#), "Sign-in code"),
        (regex(#"(?i)\blog[- ]?in (?:verification )?(?:pass)?code\b"#), "Login code"),
        (regex(#"(?i)\bverification (?:pass)?code\b"#), "Verification code"),
        (regex(#"(?i)\bsecurity (?:pass)?code\b"#), "Security code"),
        (regex(#"(?i)\b(?:authentication|two-factor|two-step|2-step|2fa|mfa) (?:pass)?code\b"#), "Authentication code"),
        (regex(#"(?i)\b(?:one|single)[- ](?:time|use) (?:[a-z-]{1,20} )?(?:passcode|code|pin)\b"#), "One-time code"),
        (regex(#"(?i)\bone[- ]time (?:[a-z-]{1,20} )?password\b|\botp\b"#), "One-time password")
    ]

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        let expression = try? NSRegularExpression(pattern: pattern)
        assert(expression != nil, "Invalid pattern: \(pattern)")
        return expression
    }
}
