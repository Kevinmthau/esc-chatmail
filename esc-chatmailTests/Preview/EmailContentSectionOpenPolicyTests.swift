import XCTest
@testable import esc_chatmail

final class EmailContentSectionOpenPolicyTests: XCTestCase {
    func testNewsletterPreviewPreparesFullEmailBeforeOpening() {
        let model = NewsletterPreviewModel(
            title: "Sale",
            subtitle: nil,
            snippet: "Open the full email.",
            heroImageURL: nil,
            heroImageDisplayMode: .fill,
            sourceLabel: "Store",
            sourceDomain: "store.example"
        )

        XCTAssertTrue(
            EmailContentSection.shouldPrepareFullEmailBeforeOpening(.newsletter(model))
        )
    }

    func testBuildingNotificationOpensWithoutPreparationGate() {
        let model = BuildingNotificationPreviewModel(
            title: "Amazon",
            isDelivery: true,
            status: .delivered,
            comment: "Placed by the service door",
            locationLine: nil,
            eventTimeLine: "Dec 2, 2:35 PM",
            staffName: "Henry Abrego",
            trackingNumber: "TBA337088696064",
            sourceLabel: "1040 Fifth Avenue",
            unitLabel: "9,10C"
        )

        XCTAssertFalse(
            EmailContentSection.shouldPrepareFullEmailBeforeOpening(.buildingNotification(model))
        )
    }

    func testHTMLPreviewOpensWithoutPreparationGate() {
        let payload = HTMLPreviewPayload(
            html: "<html><body>Message</body></html>",
            previewCacheKey: "preview-cache-key"
        )

        XCTAssertFalse(
            EmailContentSection.shouldPrepareFullEmailBeforeOpening(.html(payload))
        )
    }
}
