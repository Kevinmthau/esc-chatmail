import Foundation
@testable import esc_chatmail

/// A `q` of `users.messages.list` as `FakeGmailMailbox` reads it: the search terms the app sends
/// (sync's `after:` windows, history recovery's `in:`/`is:` listings, the delivery-unknown
/// probe's `rfc822msgid:`), and no other. A term it does not know is refused (`Unsupported`), so
/// a new query in the app fails a test instead of matching everything.
///
/// Its rules, which are the fake's reading of Gmail's and not measured against it:
/// - `after:` and `before:` take seconds since 1970 and compare `internalDate`: at or after the
///   first, before the second.
/// - `label:` names a system label (`inbox`, `sent`, `spam`, `trash`, `drafts`, `unread`,
///   `starred`, `important`); `in:` only a place (`inbox`, `sent`, `spam`, `trash`, `drafts`,
///   `anywhere`), and `is:` only a state (`unread`, `starred`, `important`), as Gmail's search
///   operators take them. A leading `-` asks for the label's absence.
/// - Spam and trash are left out, as the API leaves them out, unless the request sets
///   `includeSpamTrash` or the query names spam or trash itself. `in:anywhere` is accepted and
///   matches every message, but reaches no Spam or Trash here: Gmail's search may read it so,
///   and the app does not rely on it (`DeliveryUnknownProbePolicy` sends `includeSpamTrash`), so
///   the fake leaves `includeSpamTrash` the only way in, which a test of the probe's search pins.
struct FakeGmailQuery {
    struct Unsupported: Error, CustomStringConvertible {
        let term: String
        var description: String { "unsupported search term \(term)" }
    }

    private enum Term {
        case after(seconds: Int64)
        case before(seconds: Int64)
        case label(String, negated: Bool)
        case rfc822MessageID(String)
        case anywhere
    }

    private static let labelIDsByName = [
        "inbox": "INBOX",
        "sent": "SENT",
        "spam": "SPAM",
        "trash": "TRASH",
        "drafts": "DRAFT",
        "draft": "DRAFT",
        "unread": "UNREAD",
        "starred": "STARRED",
        "important": "IMPORTANT"
    ]
    /// What `in:` takes, `anywhere` apart.
    private static let places: Set<String> = ["inbox", "sent", "spam", "trash", "drafts"]
    /// What `is:` takes.
    private static let states: Set<String> = ["unread", "starred", "important"]

    private let terms: [Term]

    init(_ query: String?) throws {
        var terms: [Term] = []
        for token in (query ?? "").split(whereSeparator: \.isWhitespace).map(String.init) {
            terms.append(try Self.term(token))
        }
        self.terms = terms
    }

    func matches(_ entry: FakeGmailMailbox.StoredMessage, includeSpamTrash: Bool) -> Bool {
        let labels = Set(entry.labelIds)
        let millis = Int64(entry.message.internalDate ?? "") ?? 0
        var reachesSpamTrash = includeSpamTrash
        for term in terms {
            switch term {
            case .after(let seconds):
                guard millis >= seconds * 1000 else { return false }
            case .before(let seconds):
                guard millis < seconds * 1000 else { return false }
            case .label(let id, let negated):
                guard labels.contains(id) != negated else { return false }
                if !negated, id == "SPAM" || id == "TRASH" { reachesSpamTrash = true }
            case .rfc822MessageID(let wanted):
                guard Self.messageID(of: entry.message) == wanted else { return false }
            case .anywhere:
                continue
            }
        }
        return reachesSpamTrash || labels.isDisjoint(with: ["SPAM", "TRASH"])
    }

    private static func term(_ token: String) throws -> Term {
        let negated = token.hasPrefix("-")
        let body = negated ? String(token.dropFirst()) : token
        guard let colon = body.firstIndex(of: ":") else { throw Unsupported(term: token) }
        let key = body[..<colon].lowercased()
        let value = String(body[body.index(after: colon)...])
        switch (key, negated) {
        case ("after", false):
            guard let seconds = Int64(value) else { throw Unsupported(term: token) }
            return .after(seconds: seconds)
        case ("before", false):
            guard let seconds = Int64(value) else { throw Unsupported(term: token) }
            return .before(seconds: seconds)
        case ("rfc822msgid", false):
            return .rfc822MessageID(bare(value))
        case ("in", false) where value.lowercased() == "anywhere":
            return .anywhere
        case ("label", _), ("in", _), ("is", _):
            let name = value.lowercased()
            let accepted = switch key {
            case "in": places.contains(name)
            case "is": states.contains(name)
            default: true
            }
            guard accepted, let id = labelIDsByName[name] else { throw Unsupported(term: token) }
            return .label(id, negated: negated)
        default:
            throw Unsupported(term: token)
        }
    }

    private static func messageID(of message: GmailMessage) -> String? {
        message.payload?.headers?
            .first { $0.name.caseInsensitiveCompare("Message-ID") == .orderedSame }
            .map { bare($0.value) }
    }

    private static func bare(_ messageID: String) -> String {
        messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t"))
    }
}
