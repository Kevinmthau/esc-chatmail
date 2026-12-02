import XCTest
@testable import esc_chatmail

/// `BuildingLinkNotificationPreviewBuilder`: what the building notification card reads from a
/// BuildingLink mail, and which mail it refuses.
///
/// HONEST SCOPE: the fixture is transcribed from the rendered email, not its source, so these
/// pin the reader against that text laid out in table cells; a BuildingLink layout that splits
/// a label from its value differently than whitespace would is not covered.
final class BuildingLinkNotificationPreviewBuilderTests: XCTestCase {
    private let sut = BuildingLinkNotificationPreviewBuilder(locale: Locale(identifier: "en_US"))

    // MARK: - Reading the card

    /// Revert-check: returning nil from `BuildingLinkNotificationPreviewBuilder.parse` fails this.
    func testBuildPreview_amazonDeliveryClosed_readsEveryField() throws {
        let model = try XCTUnwrap(build(html: BuildingLinkNotificationFixture.html()))

        XCTAssertEqual(model.title, "Amazon")
        XCTAssertTrue(model.isDelivery)
        XCTAssertEqual(model.status, .delivered)
        XCTAssertEqual(model.comment, "Placed by the service door")
        XCTAssertNil(model.locationLine)
        XCTAssertEqual(model.staffName, "Henry Abrego")
        XCTAssertEqual(model.trackingNumber, "TBA337088696064")
        XCTAssertEqual(model.sourceLabel, "1040 Fifth Avenue")
        XCTAssertEqual(model.unitLabel, "9,10C")
        assertTime(model.eventTimeLine, contains: ["Dec", "2", "2:35", "PM"])
    }

    /// The stored plain text, when it reads as the notification, is the first source read.
    func testBuildPreview_fromStoredPlainText_readsTheSameFields() throws {
        let plainText = """
        To: 9,10C, 1040 Fifth Avenue

        The following Event has been closed by:  Henry Abrego on 12/02/2026 14:35

        Event Description:  Amazon TBA337088696064, Additional Comment: Placed by the service door.

        This is an automatic notification from BuildingLink. Do not reply to this E-mail.
        """

        let model = try XCTUnwrap(build(html: BuildingLinkNotificationFixture.html(), plainText: plainText))

        XCTAssertEqual(model.title, "Amazon")
        XCTAssertEqual(model.comment, "Placed by the service door")
        XCTAssertEqual(model.trackingNumber, "TBA337088696064")
        XCTAssertEqual(model.unitLabel, "9,10C")
    }

    /// "Fedex TRK# 385737861133": the number without the label before it, and the carrier
    /// without the label after it.
    ///
    /// Revert-check: dropping `isTrackingLabel`'s strip in `itemAndTrackingNumber` makes the
    /// title "Fedex TRK#".
    func testBuildPreview_fedExDelivery_dropsTheTrackingLabel() throws {
        let model = try XCTUnwrap(build(
            html: BuildingLinkNotificationFixture.html(description: BuildingLinkNotificationFixture.fedExDescription),
            subject: BuildingLinkNotificationFixture.fedExSubject
        ))

        XCTAssertEqual(model.title, "FedEx")
        XCTAssertEqual(model.trackingNumber, "385737861133")
        XCTAssertEqual(model.status, .delivered)
    }

    /// With no subject to copy the spelling from, the carrier is spelled as the app knows it.
    ///
    /// Revert-check: dropping the "fedex" entry of `carrierNames` makes the title "Fedex".
    func testBuildPreview_fedExWithoutADeliverySubject_spellsTheCarrierAsKnown() throws {
        let model = try XCTUnwrap(build(
            html: BuildingLinkNotificationFixture.html(description: BuildingLinkNotificationFixture.fedExDescription),
            subject: "BuildingLink notification"
        ))

        XCTAssertEqual(model.title, "FedEx")
        XCTAssertTrue(model.isDelivery)
    }

    /// Revert-check: mapping "opened" to `.delivered` in `status(verb:isDelivery:)` fails this.
    func testBuildPreview_openedDelivery_isArrived() throws {
        let model = try XCTUnwrap(build(html: BuildingLinkNotificationFixture.html(verb: "opened")))

        XCTAssertEqual(model.status, .arrived)
    }

    /// A verb the card does not know states no outcome.
    ///
    /// Revert-check: a `default: return isDelivery ? .delivered : .closed` in
    /// `status(verb:isDelivery:)` fails this.
    func testBuildPreview_unknownVerb_hasNoStatus() throws {
        let model = try XCTUnwrap(build(html: BuildingLinkNotificationFixture.html(verb: "modified")))

        XCTAssertNil(model.status)
        XCTAssertEqual(model.title, "Amazon")
    }

    func testBuildPreview_eventWithoutCarrierOrTrackingNumber_isABuildingNotice() throws {
        let model = try XCTUnwrap(build(
            html: BuildingLinkNotificationFixture.html(description: "Dry cleaning, Location: Front desk"),
            subject: "BuildingLink notification"
        ))

        XCTAssertFalse(model.isDelivery)
        XCTAssertEqual(model.title, "Dry cleaning")
        XCTAssertEqual(model.status, .closed)
        XCTAssertEqual(model.locationLine, "Front desk")
        XCTAssertNil(model.trackingNumber)
        XCTAssertNil(model.comment)
    }

    /// A subject that says delivery makes a package of an event that names no carrier.
    func testBuildPreview_unknownCarrierInADeliverySubject_keepsTheSubjectsSpelling() throws {
        let model = try XCTUnwrap(build(
            html: BuildingLinkNotificationFixture.html(description: "UNIUNI"),
            subject: "You have a UniUni delivery."
        ))

        XCTAssertTrue(model.isDelivery)
        XCTAssertEqual(model.title, "UniUni")
        XCTAssertEqual(model.status, .delivered)
    }

    func testBuildPreview_dayFirstDateWithMeridiem_readsTheDayAndTwelveHourTime() throws {
        let model = try XCTUnwrap(build(html: BuildingLinkNotificationFixture.html(dateTime: "25/12/2026 9:05 PM")))

        assertTime(model.eventTimeLine, contains: ["Dec", "25", "9:05", "PM"])
    }

    func testBuildPreview_dateWithoutTime_showsTheDayOnly() throws {
        let model = try XCTUnwrap(build(html: BuildingLinkNotificationFixture.html(dateTime: "12/02/2026")))

        assertTime(model.eventTimeLine, contains: ["Dec", "2"])
        XCTAssertFalse(model.eventTimeLine?.contains(":") ?? true)
    }

    /// The building's wall clock, in the reader's format: no zone moves 14:35.
    func testBuildPreview_twentyFourHourLocale_keepsTheWallClock() throws {
        let builder = BuildingLinkNotificationPreviewBuilder(locale: Locale(identifier: "en_GB"))
        let model = try XCTUnwrap(builder.buildPreview(
            canonicalHTML: BuildingLinkNotificationFixture.html(),
            plainText: nil,
            extractedText: nil,
            senderName: BuildingLinkNotificationFixture.senderName,
            subject: BuildingLinkNotificationFixture.amazonSubject
        ))

        assertTime(model.eventTimeLine, contains: ["2", "Dec", "14:35"])
    }

    func testItemAndTrackingNumber_splitsTheDescriptionsSeen() {
        let cases: [(String, String, String?)] = [
            ("Amazon TBA337088696064", "Amazon", "TBA337088696064"),
            ("Fedex TRK# 385737861133", "Fedex", "385737861133"),
            ("UPS Tracking #1Z999AA10123456784", "UPS", "1Z999AA10123456784"),
            ("USPS 9400111899223197428490 (2 boxes)", "USPS", "9400111899223197428490"),
            ("Dry cleaning", "Dry cleaning", nil),
            ("Flowers 2 boxes", "Flowers 2 boxes", nil)
        ]

        for (description, item, trackingNumber) in cases {
            let result = BuildingLinkNotificationPreviewBuilder.itemAndTrackingNumber(in: description)
            XCTAssertEqual(result.item, item, description)
            XCTAssertEqual(result.trackingNumber, trackingNumber, description)
        }
    }

    // MARK: - Refusals

    /// Revert-check: dropping the `isReplyOrForwardSubject` guard from `buildPreview` fails this.
    func testBuildPreview_replySubject_isRefused() {
        XCTAssertNil(build(html: BuildingLinkNotificationFixture.html(), subject: "Re: You have an Amazon delivery."))
    }

    /// A thread quoting a notification is a conversation, not the notification.
    ///
    /// Revert-check: dropping the `quotedConversationMarkers` guard from `parse` fails this.
    func testBuildPreview_quotedNotification_isRefused() {
        let html = BuildingLinkNotificationFixture.html(
            quotedLeadIn: "<p>Did this one come up yet?</p><p>On Tue, Dec 2, 2026 at 2:35 PM 1040 Fifth Avenue &lt;1040fifth@verizon.net&gt; wrote:</p>"
        )

        XCTAssertNil(build(html: html, subject: "Amazon delivery"))
    }

    /// Revert-check: dropping the footer guard from `parse` fails this.
    func testBuildPreview_withoutBuildingLinksFooter_isRefused() {
        let html = BuildingLinkNotificationFixture.html()
            .replacingOccurrences(of: "This is an automatic notification from BuildingLink.", with: "")

        XCTAssertNil(build(html: html))
    }

    func testBuildPreview_withoutAnEventDescription_isRefused() {
        let html = BuildingLinkNotificationFixture.html()
            .replacingOccurrences(of: "Event Description:", with: "Details:")

        XCTAssertNil(build(html: html))
    }

    /// The scan for BuildingLink's name is the first thing asked of the HTML.
    ///
    /// Revert-check: dropping the `buildinglink` scan from `buildPreview` fails this, because the
    /// plain text alone reads as a notification.
    func testBuildPreview_htmlThatNeverNamesBuildingLink_isRefused() {
        let plainText = """
        To: 9,10C, 1040 Fifth Avenue
        The following Event has been closed by: Henry Abrego on 12/02/2026 14:35
        Event Description: Amazon TBA337088696064
        This is an automatic notification from BuildingLink.
        """

        XCTAssertNil(build(html: "<html><body><p>Hello</p></body></html>", plainText: plainText))
    }

    // MARK: - Card text

    func testCardAccessibilityLabel_saysStatusCarrierCommentAndTime() throws {
        let model = try XCTUnwrap(build(html: BuildingLinkNotificationFixture.html()))
        let label = BuildingNotificationPreviewCard.accessibilityLabel(for: model)

        XCTAssertTrue(label.hasPrefix("Package, Delivered, Amazon, Placed by the service door, "), label)
        XCTAssertTrue(label.contains("by Henry Abrego"), label)
        XCTAssertTrue(label.hasSuffix("tracking number TBA337088696064, 1040 Fifth Avenue, 9,10C"), label)
    }

    func testCardTimeAndStaffLine_joinsWhicheverHalfTheMailGave() throws {
        let model = try XCTUnwrap(build(html: BuildingLinkNotificationFixture.html(staffName: "")))

        XCTAssertNil(model.staffName)
        XCTAssertEqual(BuildingNotificationPreviewCard.timeAndStaffLine(for: model), model.eventTimeLine)
    }

    // MARK: - Helpers

    private func build(
        html: String,
        plainText: String? = nil,
        subject: String = BuildingLinkNotificationFixture.amazonSubject
    ) -> BuildingNotificationPreviewModel? {
        sut.buildPreview(
            canonicalHTML: html,
            plainText: plainText,
            extractedText: nil,
            senderName: BuildingLinkNotificationFixture.senderName,
            subject: subject
        )
    }

    /// The system's date format differs between OS releases ("Dec 2, 2:35 PM", "Dec 2 at
    /// 2:35 PM"), so the parts are checked, not the punctuation between them.
    private func assertTime(
        _ line: String?,
        contains parts: [String],
        file: StaticString = #filePath,
        line testLine: UInt = #line
    ) {
        guard let line else {
            XCTFail("No event time", file: file, line: testLine)
            return
        }
        for part in parts {
            XCTAssertTrue(line.contains(part), "\(line) lacks \(part)", file: file, line: testLine)
        }
    }
}
