import CoreData

/// What an `OutboundSendMutationRecord` says about its send, read from its two
/// remote columns (architecture review 2026-11, outbound-and-actions#6).
///
/// The state is stored with no column of its own, and no schema change is
/// planned: `remoteCommittedThreadId` is nil until Gmail answers with the sent
/// message, and `remoteCommittedMessageId` holds either that message's Gmail ID
/// or one of three local markers (`Marker`). This type and
/// `OutboundSendMutationRecord+RecordState.swift` are the only readers and
/// writers of the markers; every other reader asks one of them, through a
/// state, a marker, or a named predicate that reproduces that reader's own
/// subset. `OutboundSendRecordStateTests.testRemoteColumnsAndMarkerStrings_appearOnlyInTheDecoderFiles` pins that.
///
/// The readers do not all ask the same question, and the predicates keep them
/// apart: sync's echo match counts all three markers whatever the thread
/// column holds, history's excluded-echo admission only in-flight and
/// ambiguous ones, the participant-set split's deferral only pre-admission and
/// in-flight records with no thread. Collapsing them to "is a local marker"
/// changes which echoes history admits.
enum OutboundSendRecordState: Equatable, Sendable {
    /// No marker and no thread: saved at optimistic creation, before the
    /// transmission barrier. Live work while this process runs; cold recovery
    /// converts it to `notSent`.
    case preAdmission
    /// The in-flight marker with no thread: admitted at the barrier, no answer
    /// yet. Cold recovery converts it to `ambiguous`.
    case inFlight
    /// The ambiguous marker with no thread: "Delivery unknown", never resent.
    case ambiguous
    /// The not-sent marker with no thread: definitely not sent.
    case notSent
    /// A Gmail message ID and thread ID: Gmail accepted the message.
    case committed(GmailSendService.SendResult)
    /// Any other combination, which the app does not write (a marker beside a
    /// thread ID, a thread ID with no message ID, an empty string). Reads as
    /// no send state at all.
    case unrecognized

    /// The values the app writes into `remoteCommittedMessageId` in place of
    /// a Gmail message ID.
    enum Marker: CaseIterable, Equatable, Sendable {
        case inFlight
        case ambiguous
        case notSent

        /// The stored strings. Earlier builds wrote them, so they never change.
        var storedValue: String {
            switch self {
            case .inFlight: return OutboundSendRemoteState.inFlightMessageID
            case .ambiguous: return OutboundSendRemoteState.ambiguousMessageID
            case .notSent: return OutboundSendRemoteState.notSentMessageID
            }
        }

        init?(storedValue: String?) {
            guard let storedValue,
                  let marker = Self.allCases.first(where: { $0.storedValue == storedValue }) else {
                return nil
            }
            self = marker
        }
    }

    /// The states a record holds with no thread ID: the ones the named
    /// predicates can ask for.
    enum Local: CaseIterable, Equatable, Sendable {
        case preAdmission
        case inFlight
        case ambiguous
        case notSent

        fileprivate var marker: Marker? {
            switch self {
            case .preAdmission: return nil
            case .inFlight: return .inFlight
            case .ambiguous: return .ambiguous
            case .notSent: return .notSent
            }
        }
    }

    init(messageID: String?, threadID: String?) {
        guard let threadID else {
            guard let messageID else {
                self = .preAdmission
                return
            }
            switch Marker(storedValue: messageID) {
            case .inFlight: self = .inFlight
            case .ambiguous: self = .ambiguous
            case .notSent: self = .notSent
            case nil: self = .unrecognized
            }
            return
        }
        guard let messageID,
              Marker(storedValue: messageID) == nil,
              !messageID.isEmpty,
              !threadID.isEmpty else {
            self = .unrecognized
            return
        }
        self = .committed(GmailSendService.SendResult(messageId: messageID, threadId: threadID))
    }

    /// What the message's bubble shows. Pre-admission is `.sending`: while
    /// this process is alive, that definite pre-admission state is still
    /// active work.
    var deliveryState: OutboundSendDeliveryState {
        switch self {
        case .preAdmission, .inFlight:
            return .sending
        case .ambiguous:
            return .deliveryUnknown
        case .notSent:
            return .notSent
        case .committed, .unrecognized:
            return .none
        }
    }

    /// Gmail's answer, for a committed send.
    var committedResult: GmailSendService.SendResult? {
        if case .committed(let result) = self { return result }
        return nil
    }

    // MARK: - Named predicates

    /// The attribute the state is stored in. Private: a reader that needs a record's
    /// Gmail message ID from a dictionary fetch asks `gmailMessageIDFetchProperties` and
    /// `gmailMessageID(inFetchedRow:)`.
    private static let messageIDColumn = "remoteCommittedMessageId"

    /// The properties a dictionary fetch of `OutboundSendMutationRecord` adds to read
    /// `gmailMessageID(inFetchedRow:)`.
    static let gmailMessageIDFetchProperties = [messageIDColumn]

    /// The Gmail message ID a fetched dictionary row names: nil where its column is nil or
    /// holds a marker, which names no message (`ContentEvictionExclusions`).
    static func gmailMessageID(inFetchedRow row: NSDictionary) -> String? {
        guard let value = row[messageIDColumn] as? String, Marker(storedValue: value) == nil else {
            return nil
        }
        return value
    }

    /// Records in exactly one of `states`: no thread ID, and a message-ID
    /// column that is nil (pre-admission) or the state's marker.
    static func predicate(inAnyOf states: [Local]) -> NSPredicate {
        let markers = states.compactMap(\.marker).map(\.storedValue)
        let includesPreAdmission = states.contains(.preAdmission)
        let messageIDTerm: String
        let arguments: [Any]
        switch (includesPreAdmission, markers.count) {
        case (true, 0):
            messageIDTerm = "remoteCommittedMessageId == nil"
            arguments = []
        case (true, 1):
            messageIDTerm = "(remoteCommittedMessageId == nil OR remoteCommittedMessageId == %@)"
            arguments = markers
        case (true, _):
            messageIDTerm = "(remoteCommittedMessageId == nil OR remoteCommittedMessageId IN %@)"
            arguments = [markers]
        case (false, 1):
            messageIDTerm = "remoteCommittedMessageId == %@"
            arguments = markers
        case (false, _):
            messageIDTerm = "remoteCommittedMessageId IN %@"
            arguments = [markers]
        }
        return NSPredicate(
            format: "remoteCommittedThreadId == nil AND \(messageIDTerm)",
            argumentArray: arguments
        )
    }

    /// Records whose message-ID column holds one of `markers`, whatever their
    /// thread column holds.
    static func predicate(messageIDColumnHoldsAnyOf markers: [Marker]) -> NSPredicate {
        let values = markers.map(\.storedValue)
        if values.count == 1 {
            return NSPredicate(format: "remoteCommittedMessageId == %@", values[0])
        }
        return NSPredicate(format: "remoteCommittedMessageId IN %@", values)
    }

    /// Records whose message-ID column names one of these Gmail message IDs.
    static func predicate(committedToAnyOf gmailMessageIDs: [String]) -> NSPredicate {
        NSPredicate(format: "remoteCommittedMessageId IN %@", gmailMessageIDs)
    }
}

/// The two remote columns of an `OutboundSendMutationRecord`, carried as one
/// opaque value by a snapshot that copies them off a record and later writes
/// them back unchanged (`OptimisticSendMutationSnapshot`).
struct OutboundSendRecordColumns: Equatable, Sendable {
    fileprivate let messageID: String?
    fileprivate let threadID: String?

    /// No marker and no thread: a record before admission.
    static let preAdmission = OutboundSendRecordColumns(messageID: nil, threadID: nil)

    var state: OutboundSendRecordState {
        OutboundSendRecordState(messageID: messageID, threadID: threadID)
    }

    init(record: OutboundSendMutationRecord) {
        self.messageID = record.remoteCommittedMessageId
        self.threadID = record.remoteCommittedThreadId
    }

    private init(messageID: String?, threadID: String?) {
        self.messageID = messageID
        self.threadID = threadID
    }

    func write(to record: OutboundSendMutationRecord) {
        record.remoteCommittedMessageId = messageID
        record.remoteCommittedThreadId = threadID
    }
}

/// The three local markers' stored strings. Earlier builds wrote them, so they
/// never change. Only `OutboundSendRecordState.Marker` reads them in the app:
/// every reader asks `OutboundSendRecordState` (architecture review 2026-11,
/// outbound-and-actions#6). Tests write them into fixtures directly. Kept in this
/// file, the decoder's, so no other app file needs to name them.
enum OutboundSendRemoteState {
    static let inFlightMessageID = "__esc_in_flight_remote_send_v1__"
    static let ambiguousMessageID = "__esc_ambiguous_remote_send_v1__"
    static let notSentMessageID = "__esc_definite_remote_send_failure_v1__"
}
