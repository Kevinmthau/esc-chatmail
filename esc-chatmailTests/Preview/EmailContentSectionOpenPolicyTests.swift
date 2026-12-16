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
            staffName: "Sam Rivera",
            trackingNumber: "TBA123456789012",
            sourceLabel: "100 Main Street",
            unitLabel: "4,5B"
        )

        XCTAssertFalse(
            EmailContentSection.shouldPrepareFullEmailBeforeOpening(.buildingNotification(model))
        )
    }

    func testSharedLinkOpensWithoutPreparationGate() {
        let model = SharedLinkPreviewModel(
            title: "The Harbor Bridge Vote Is Over",
            pageURL: "https://www.example-times.com/bridge.html",
            sourceLabel: "example-times.com",
            excerpt: nil,
            imageURL: nil,
            note: nil
        )

        XCTAssertFalse(
            EmailContentSection.shouldPrepareFullEmailBeforeOpening(.sharedLink(model))
        )
    }

    func testVerificationCodeOpensWithoutPreparationGate() {
        let model = VerificationCodePreviewModel(
            title: "Sign-in code",
            code: "482913",
            copyText: "482913",
            lifetime: nil,
            sourceLabel: nil
        )

        XCTAssertFalse(
            EmailContentSection.shouldPrepareFullEmailBeforeOpening(.verificationCode(model))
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
