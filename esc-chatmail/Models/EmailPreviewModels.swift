import CoreGraphics
import Foundation

enum EmailPreviewKind: String, Equatable, Sendable {
    case personToPerson
    case transactional
    case newsletter
}

enum EmailPreviewClassificationSignal: String, Equatable, Sendable {
    case unsubscribeFooter
    case managePreferences
    case viewInBrowser
    case marketingFooter
    case largeHTMLBody
    case manyImages
    case manyTables
    case manyLinks
    case senderNewsletter
    case senderNoReply
    case noReplyLanguage
    case subjectDigest
    case transactionalKeywords
    case callToActionLanguage
    case replyChainMarkers
    case conversationalGreeting
}

struct EmailPreviewClassification: Equatable, Sendable {
    let kind: EmailPreviewKind
    let newsletterScore: Int
    let transactionalScore: Int
    let signals: [EmailPreviewClassificationSignal]
}

struct EmailPreviewImage: Equatable, Sendable {
    let sourceURL: String
    let width: Int?
    let height: Int?
    /// Lowercased `alt` and `class` of the `<img>`, plus the class or id of an
    /// enclosing logo-only container (`EmailPreviewDOMQuery`), for hint matching.
    let descriptor: String
    /// The `alt` attribute alone, whitespace-normalized, original case.
    let altText: String?
    let followingText: String
    let index: Int
}

struct EmailPreviewHTMLSummary: Equatable, Sendable {
    let h1Text: String?
    let h2Text: String?
    let titleText: String?
    let preheaderText: String?
    let actionLinkTexts: [String]
}

struct EmailPreviewExtractedContent: Equatable, Sendable {
    let plainText: String?
    let htmlText: String?
    let images: [EmailPreviewImage]
    let htmlSummary: EmailPreviewHTMLSummary
}

struct EmailPreviewSource: Equatable, Sendable {
    let messageId: String
    let sourceSignature: String
    let canonicalHTML: String?
    let plainText: String?
    let extractedText: String?
    let extractedImages: [EmailPreviewImage]
    let htmlSummary: EmailPreviewHTMLSummary
    let classification: EmailPreviewClassification
    var sourceKind: CanonicalEmailSourceKind = .html
    var hasHTMLSource: Bool = true

    init(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String?,
        plainText: String?,
        extractedText: String?,
        extractedImages: [EmailPreviewImage],
        htmlSummary: EmailPreviewHTMLSummary,
        classification: EmailPreviewClassification,
        sourceKind: CanonicalEmailSourceKind = .html,
        hasHTMLSource: Bool = true
    ) {
        self.messageId = messageId
        self.sourceSignature = sourceSignature
        self.canonicalHTML = canonicalHTML
        self.plainText = plainText
        self.extractedText = extractedText
        self.extractedImages = extractedImages
        self.htmlSummary = htmlSummary
        self.classification = classification
        self.sourceKind = sourceKind
        self.hasHTMLSource = hasHTMLSource
    }
}

extension EmailPreviewClassification {
    var diagnosticSummary: String {
        let signalSummary = signals.map(\.rawValue).joined(separator: ",")
        return "kind=\(kind.rawValue) newsletter=\(newsletterScore) transactional=\(transactionalScore) signals=[\(signalSummary)]"
    }
}

enum NewsletterPreviewHeroImageDisplayMode: String, Equatable, Sendable {
    case fill
    case fit
}

extension NewsletterPreviewHeroImageDisplayMode {
    /// Falls back to the decoded image's actual aspect ratio when HTML metadata was
    /// too sparse to classify very wide hero images correctly.
    static func resolved(preferred: Self, imageSize: CGSize) -> Self {
        guard imageSize.width > 1, imageSize.height > 1 else {
            return preferred
        }

        if preferred == .fit {
            return .fit
        }

        let aspectRatio = imageSize.width / imageSize.height
        return aspectRatio >= 2.8 ? .fit : .fill
    }
}

struct NewsletterPreviewModel: Equatable, Sendable {
    let title: String
    let subtitle: String?
    let snippet: String
    let heroImageURL: String?
    let heroImageDisplayMode: NewsletterPreviewHeroImageDisplayMode
    let sourceLabel: String?
    let sourceDomain: String?
}

enum TransactionalPreviewImageStyle: String, Equatable, Sendable {
    case avatar
    case card
}

struct TransactionalPreviewModel: Equatable, Sendable {
    let title: String
    let subtitle: String?
    let amount: String?
    let status: String?
    let actionLabel: String?
    let detailLine: String?
    let imageURL: String?
    let imageStyle: TransactionalPreviewImageStyle
    let sourceLabel: String?
    let sourceDomain: String?
}

struct CalendarInvitePreviewModel: Equatable, Sendable {
    let title: String
    let monthSymbol: String
    let dayNumber: String
    let weekdaySymbol: String
    let dateTimeLine: String
    let locationLine: String?
    let organizerLine: String?
    let status: String?
    let actionLabel: String
    let sourceLabel: String?
}

/// A booking-system reservation (court, tee time, lane, class) as its summary card shows
/// it. Built by `ReservationSummaryPreviewBuilder` from `ReservationSummaryParser`.
struct ReservationSummaryPreviewModel: Equatable, Sendable {
    let title: String
    let monthSymbol: String
    let dayNumber: String
    let weekdaySymbol: String
    /// "1:00 – 2:00 PM": the card's clock row, beside a date tile that already shows the day.
    let timeLine: String
    /// "Sunday, Nov 1 • 1:00 – 2:00 PM": the spoken form, for VoiceOver.
    let dateTimeLine: String
    let locationLine: String?
    let peopleLine: String?
    /// "Cancel by Sat, Oct 31, 1:00 PM", from the notice the email requires.
    let cancellationLine: String?
    let status: ReservationSummaryParser.Summary.Status?
    /// The venue the email names above its greeting, else the sender's display name.
    let sourceLabel: String?
}

enum NetlifyDeployStatus: String, Equatable, Sendable {
    case processing
    case ready
    case failed

    var displayText: String {
        switch self {
        case .processing: return "Processing"
        case .ready: return "Ready"
        case .failed: return "Failed"
        }
    }
}

struct NetlifyDeployPreviewModel: Equatable, Sendable {
    let title: String
    let status: NetlifyDeployStatus
    let project: String
    let repoSlug: String?
    let commitSHA: String?
    let deployLogURL: String?
    let sourceLabel: String
}

/// Where a building's event stands, from the verb BuildingLink's notification uses ("The
/// following Event has been closed by: …"). Nil on the model when the verb is one this does not
/// know, so the card never states an outcome the mail did not.
enum BuildingNotificationStatus: String, Equatable, Sendable {
    /// A delivery's event was opened: the building has the package.
    case arrived
    /// A delivery's event was closed: the desk handed the package over or placed it at the
    /// unit ("Placed by the service door").
    case delivered
    /// Any other event was opened.
    case opened
    /// Any other event was closed.
    case closed

    var displayText: String {
        switch self {
        case .arrived: return "Arrived"
        case .delivered: return "Delivered"
        case .opened: return "Open"
        case .closed: return "Closed"
        }
    }
}

/// An apartment building's BuildingLink event notification ("You have an Amazon delivery.") as
/// its summary card shows it. Built by `BuildingLinkNotificationPreviewBuilder`.
struct BuildingNotificationPreviewModel: Equatable, Sendable {
    /// The carrier a delivery names ("Amazon", "FedEx"), else the event's description
    /// ("Dry cleaning").
    let title: String
    /// Whether the event is a package: the card's icon and its status words follow it.
    let isDelivery: Bool
    let status: BuildingNotificationStatus?
    /// The desk's comment, "Placed by the service door".
    let comment: String?
    /// The event's own "Location:" field, where the mail has one.
    let locationLine: String?
    /// When the desk logged the change, as the mail wrote it in the building's time:
    /// "Dec 2, 2:35 PM".
    let eventTimeLine: String?
    /// Who at the desk logged it, "Sam Rivera".
    let staffName: String?
    let trackingNumber: String?
    /// The building the mail is addressed to ("100 Main Street"), else the sender's name.
    let sourceLabel: String
    /// The unit the mail is addressed to, "4,5B".
    let unitLabel: String?
}

/// A web page shared through Safari's Share ▸ Mail (on the iPhone, the iPad and the Mac) as its
/// summary card shows it: the page's picture, title, opening lines and site, as a messaging app
/// draws a shared link. Built by `SharedLinkPreviewBuilder` from the mail alone; nothing is
/// fetched from the page.
struct SharedLinkPreviewModel: Equatable, Sendable {
    /// The page's headline: the reader's title, else the page's own (`og:title`, its first
    /// `h1`), else the mail's subject, which Safari fills with the page's title.
    let title: String
    /// The shared page's address, as the mail's first line gives it.
    let pageURL: String
    /// The site's own name where the page states one (`og:site_name`), else the page's host
    /// without a leading "www.": "nytimes.com".
    let sourceLabel: String
    /// The page's opening paragraph, or its stated description.
    let excerpt: String?
    /// The page's lead picture, an absolute http(s) address; nil where it has none the card
    /// can load.
    let imageURL: String?
    /// What the sender wrote above the shared page, if anything.
    let note: String?
}

/// A sign-in or verification code an automated email was sent to deliver, as its card shows it.
/// Built by `VerificationCodePreviewBuilder`.
struct VerificationCodePreviewModel: Equatable, Sendable {
    /// What the email calls the code: "Sign-in code".
    let title: String
    /// The code as the email writes it: "482913", "123 456", "ABC-DEF".
    let code: String
    /// What Copy puts on the clipboard: the code without the spaces that only group it
    /// (`VerificationCodeReader.pasteForm`).
    let copyText: String
    /// "Works for 10 minutes", where the email says.
    let lifetime: String?
    /// The sender's name, else the domain the email came from.
    let sourceLabel: String?
}
