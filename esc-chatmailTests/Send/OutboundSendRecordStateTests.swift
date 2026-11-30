import XCTest
import CoreData
@testable import esc_chatmail

/// The one decoder of a send record's remote columns, and the named predicates
/// each reader asks it for (architecture review 2026-11, outbound-and-actions#6).
///
/// The predicates are run against a store holding a record in every state,
/// so each test names the exact subset its reader matched before the decoder
/// existed. Every suite is on its own main-queue context, which it touches
/// directly.
@MainActor
final class OutboundSendRecordStateTests: XCTestCase {
    private typealias State = OutboundSendRecordState

    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        context = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        context = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - Decoding

    /// Every combination of the two columns the decoder can be handed, and
    /// what the bubble shows for it, which is what `deliveryState(messageID:
    /// threadID:)` answered before the decoder.
    ///
    /// Revert-check: `OutboundSendRecordState.init(messageID:threadID:)`'s
    /// thread guard (markers decoded before it, a marker beside a thread ID
    /// reads as its state).
    func testInit_everyColumnPair_decodesAsTheOldReadersDid() {
        let ambiguous = OutboundSendRemoteState.ambiguousMessageID
        let rows: [(String?, String?, State, OutboundSendDeliveryState)] = [
            (nil, nil, .preAdmission, .sending),
            (OutboundSendRemoteState.inFlightMessageID, nil, .inFlight, .sending),
            (ambiguous, nil, .ambiguous, .deliveryUnknown),
            (OutboundSendRemoteState.notSentMessageID, nil, .notSent, .notSent),
            ("gmail-1", "thread-1", .committed(.init(messageId: "gmail-1", threadId: "thread-1")), .none),
            ("gmail-1", nil, .unrecognized, .none),
            (ambiguous, "thread-1", .unrecognized, .none),
            (nil, "thread-1", .unrecognized, .none),
            ("", "thread-1", .unrecognized, .none),
            ("gmail-1", "", .unrecognized, .none),
            ("", nil, .unrecognized, .none)
        ]
        for (messageID, threadID, state, delivery) in rows {
            let decoded = State(messageID: messageID, threadID: threadID)
            XCTAssertEqual(decoded, state, "\(String(describing: messageID)), \(String(describing: threadID))")
            XCTAssertEqual(decoded.deliveryState, delivery, "\(String(describing: messageID)), \(String(describing: threadID))")
        }
    }

    /// The markers' stored strings are what earlier builds wrote: a changed
    /// one would read every record those builds left as a Gmail message ID.
    func testMarker_storedValues_neverChange() {
        XCTAssertEqual(State.Marker.inFlight.storedValue, "__esc_in_flight_remote_send_v1__")
        XCTAssertEqual(State.Marker.ambiguous.storedValue, "__esc_ambiguous_remote_send_v1__")
        XCTAssertEqual(State.Marker.notSent.storedValue, "__esc_definite_remote_send_failure_v1__")
        for marker in State.Marker.allCases {
            XCTAssertEqual(State.Marker(storedValue: marker.storedValue), marker)
        }
        XCTAssertNil(State.Marker(storedValue: nil))
        XCTAssertNil(State.Marker(storedValue: "gmail-1"))
    }

    /// The writers store what the decoder reads back, and a stored marker
    /// clears the thread column.
    func testStore_markerAndCommittedSend_readBackAsTheirStates() throws {
        let record = insertRecord(id: "write", messageID: nil, threadID: "stale-thread")
        record.storeLocalMarker(.ambiguous)
        XCTAssertEqual(record.recordState, .ambiguous)
        XCTAssertEqual(record.localMarker, .ambiguous)
        XCTAssertNil(record.remoteCommittedGmailMessageID)

        let result = GmailSendService.SendResult(messageId: "gmail-9", threadId: "thread-9")
        record.storeCommittedSend(result)
        XCTAssertEqual(record.recordState, .committed(result))
        XCTAssertNil(record.localMarker)
        XCTAssertEqual(record.remoteCommittedGmailMessageID, "gmail-9")

        let columns = OutboundSendRecordColumns(record: record)
        let other = insertRecord(id: "copy", messageID: nil, threadID: nil)
        columns.write(to: other)
        XCTAssertEqual(other.recordState, .committed(result))
    }

    // MARK: - Named predicates

    /// The mailbox report's "sending" count, and the participant-set split's
    /// deferral: no thread, and no marker or the in-flight one.
    ///
    /// Revert-check: `OutboundSendRecordState.predicate(inAnyOf:)`'s
    /// `remoteCommittedThreadId == nil` term (dropped, the in-flight marker
    /// beside a thread is counted).
    func testPredicateInAnyOf_preAdmissionAndInFlight_matchesOnlyThose() throws {
        try seedEveryState()
        XCTAssertEqual(try ids(State.predicate(inAnyOf: [.preAdmission, .inFlight])), ["pre", "inFlight"])
    }

    /// The report's "delivery unknown" and "not sent" counts, and the forward
    /// recovery chain's pending records (pre-admission or not sent).
    func testPredicateInAnyOf_singleStates_andPreAdmissionWithNotSent() throws {
        try seedEveryState()
        XCTAssertEqual(try ids(State.predicate(inAnyOf: [.ambiguous])), ["ambiguous"])
        XCTAssertEqual(try ids(State.predicate(inAnyOf: [.notSent])), ["notSent"])
        XCTAssertEqual(try ids(State.predicate(inAnyOf: [.preAdmission, .notSent])), ["pre", "notSent"])
        XCTAssertEqual(try ids(State.predicate(inAnyOf: [.preAdmission])), ["pre"])
        XCTAssertEqual(
            try ids(State.predicate(inAnyOf: [.inFlight, .ambiguous, .notSent])),
            ["inFlight", "ambiguous", "notSent"]
        )
    }

    /// History's excluded-echo admission (in-flight and ambiguous), sync's
    /// echo match (every marker) and the delivery probe's fetch (ambiguous):
    /// the message-ID column alone, so a marker beside a thread ID matches.
    func testPredicateMessageIDColumnHolds_ignoresTheThreadColumn() throws {
        try seedEveryState()
        XCTAssertEqual(
            try ids(State.predicate(messageIDColumnHoldsAnyOf: [.inFlight, .ambiguous])),
            ["inFlight", "ambiguous", "inFlightBesideThread"]
        )
        XCTAssertEqual(
            try ids(State.predicate(messageIDColumnHoldsAnyOf: State.Marker.allCases)),
            ["inFlight", "ambiguous", "notSent", "inFlightBesideThread"]
        )
        XCTAssertEqual(try ids(State.predicate(messageIDColumnHoldsAnyOf: [.ambiguous])), ["ambiguous"])
    }

    /// A lookup by Gmail message ID matches the committed record that names it.
    func testPredicateCommittedToAnyOf_matchesByGmailMessageID() throws {
        try seedEveryState()
        XCTAssertEqual(try ids(State.predicate(committedToAnyOf: ["gmail-1", "gmail-absent"])), ["committed"])
    }

    // MARK: - Source

    /// Only the decoder's two files read the remote columns or the markers'
    /// strings, which `OutboundSendRecordState.swift` declares beside the
    /// decoder: every other reader asks a state, a marker, a named predicate or
    /// `gmailMessageID(inFetchedRow:)`, so a new reader cannot match a subset of
    /// the markers by hand. `ManagedObjects.swift` declares the columns. Tests
    /// still write the strings into their fixtures.
    ///
    /// Revert-check: put one reader back on the raw column (DeliveryUnknownProbe's
    /// `remoteCommittedMessageId == %@`) and this fails, naming its file.
    func testRemoteColumnsAndMarkerStrings_appearOnlyInTheDecoderFiles() throws {
        let allowed: Set<String> = [
            "esc-chatmail/Services/CoreData/ManagedObjects.swift",
            "esc-chatmail/Services/Send/OutboundSendRecordState.swift",
            "esc-chatmail/Services/Send/OutboundSendMutationRecord+RecordState.swift"
        ]
        let needles = [
            "remoteCommittedMessageId",
            "remoteCommittedThreadId",
            "OutboundSendRemoteState",
            // The column's name, not the predicate label `messageIDColumnHoldsAnyOf:`.
            ".messageIDColumn",
            "__esc_"
        ]
        var offenders: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") where !allowed.contains(path) {
            let source = try repositorySource(path)
            for needle in needles where source.contains(needle) {
                offenders.append("\(path): \(needle)")
            }
        }
        XCTAssertEqual(offenders, [], "Read a send record's state through OutboundSendRecordState")
    }

    // MARK: - Fixtures

    /// A record in every state, plus one the app does not write (the
    /// in-flight marker beside a thread ID), which the column-only
    /// predicates still match.
    private func seedEveryState() throws {
        insertRecord(id: "pre", messageID: nil, threadID: nil)
        insertRecord(id: "inFlight", messageID: OutboundSendRemoteState.inFlightMessageID, threadID: nil)
        insertRecord(id: "ambiguous", messageID: OutboundSendRemoteState.ambiguousMessageID, threadID: nil)
        insertRecord(id: "notSent", messageID: OutboundSendRemoteState.notSentMessageID, threadID: nil)
        insertRecord(id: "committed", messageID: "gmail-1", threadID: "thread-1")
        insertRecord(id: "inFlightBesideThread", messageID: OutboundSendRemoteState.inFlightMessageID, threadID: "thread-2")
        try context.save()
    }

    @discardableResult
    private func insertRecord(id: String, messageID: String?, threadID: String?) -> OutboundSendMutationRecord {
        let record = OutboundSendMutationRecord(context: context)
        record.id = id
        record.createdAt = Date(timeIntervalSince1970: 1_000)
        record.remoteCommittedMessageId = messageID
        record.remoteCommittedThreadId = threadID
        return record
    }

    /// The matching records' IDs, in the order `seedEveryState` inserts them.
    private func ids(_ predicate: NSPredicate) throws -> [String] {
        let order = ["pre", "inFlight", "ambiguous", "notSent", "committed", "inFlightBesideThread"]
        let request = OutboundSendMutationRecord.fetchRequest()
        request.predicate = predicate
        let matched = Set(try context.fetch(request).map(\.id))
        return order.filter(matched.contains)
    }
}
