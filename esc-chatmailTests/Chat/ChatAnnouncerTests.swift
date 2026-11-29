import CoreData
import SwiftUI
import XCTest
@testable import esc_chatmail

/// The open chat's announcer (architecture review 2026-11, gap-accessibility-architecture#2): it
/// speaks what the policy says, every time, queued, and posts through the closure it is given,
/// which here records.
///
/// HONEST SCOPE: that VoiceOver queues a `.low`-priority announcement behind its current speech,
/// rather than dropping it, is UIKit's documented behavior (`UIAccessibilityPriorityLow`);
/// nothing was heard here, and what the Mac does with the priority is not measured.
@MainActor
final class ChatAnnouncerTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// Every layout's arrivals are announced, however close together: each was marked read in
    /// Gmail, and a dropped announcement was mail the user never learned of.
    ///
    /// Revert-check: a spacing guard put back in `ChatAnnouncer.announceArrivals` (any arrival
    /// within 3 s of the last dropped) fails this.
    func testAnnounceArrivals_backToBack_speaksEachLayout() {
        var spoken: [String] = []
        let announcer = ChatAnnouncer(post: { spoken.append($0) })

        announcer.announceArrivals([makeIncomingRow(sender: "Alice Smith")])
        announcer.announceArrivals([makeIncomingRow(sender: "Bob Jones")])

        XCTAssertEqual(spoken, ["New message from Alice Smith", "New message from Bob Jones"])
    }

    /// Rows that make no announcement (the user's own, or none) post nothing.
    func testAnnounceArrivals_nothingToSay_postsNothing() {
        var spoken: [String] = []
        let announcer = ChatAnnouncer(post: { spoken.append($0) })

        announcer.announceArrivals([])

        XCTAssertEqual(spoken, [])
    }

    /// Several failed replies are one post.
    ///
    /// Revert-check: posting each reply's text on its own in `ChatAnnouncer.announceSendOutcomes`
    /// fails this.
    func testAnnounceSendOutcomes_severalFailedReplies_postOnce() {
        var spoken: [String] = []
        let announcer = ChatAnnouncer(post: { spoken.append($0) })
        let first = ChatMessageDisplayIdentity.outboundSend(optimisticMessageID: "reply-\(UUID().uuidString)")
        let second = ChatMessageDisplayIdentity.outboundSend(optimisticMessageID: "reply-\(UUID().uuidString)")

        announcer.announceSendOutcomes(old: [first: .sending, second: .sending], new: [first: .sendFailed, second: .notSent])

        XCTAssertEqual(spoken, ["1 message was not sent. 1 message failed to send"])
    }

    /// The app's post is a low-priority announcement, which UIKit documents
    /// (`UIAccessibilityPriorityLow`) as waiting behind VoiceOver's current speech instead of
    /// interrupting it, so a second layout's arrivals are spoken after the first's.
    ///
    /// Revert-check: `.default` in place of `.low` in `ChatAnnouncer.queued` (which interrupts
    /// VoiceOver's current speech) fails this.
    func testQueued_isALowPriorityAnnouncementOfTheText() {
        let announcement = ChatAnnouncer.queued("New message from Alice Smith")

        XCTAssertEqual(String(announcement.characters), "New message from Alice Smith")
        XCTAssertEqual(announcement.runs.count, 1)
        XCTAssertEqual(announcement.runs.first?.accessibilitySpeechAnnouncementPriority, .low)
    }

    private func makeIncomingRow(sender: String) -> ChatMessageRowModel {
        ChatMessageRowModelMapper.map(
            MessageBuilder()
                .withId("announcer-\(UUID().uuidString)")
                .withSender(email: "sender@example.com", name: sender)
                .build(in: viewContext)
        )
    }
}
