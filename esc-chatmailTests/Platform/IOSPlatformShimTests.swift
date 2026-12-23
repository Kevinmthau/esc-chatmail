#if os(iOS)
import XCTest
import UIKit
import Contacts
@testable import esc_chatmail

/// The Mac port routed several iOS-only reads through `Platform/` shims. On iOS each must return
/// exactly what the code read before, so the port changes nothing there; these pin that.
@MainActor
final class IOSPlatformShimTests: XCTestCase {
    /// Revert-check: changing the iOS branch of `PlatformScreen.width` makes this fail.
    func testPlatformScreenWidth_onIOS_isMainScreenWidth() {
        XCTAssertEqual(PlatformScreen.width, UIScreen.main.bounds.width)
    }

    /// The plain-text original-email reader sets its body font through `PlatformFont`; on iOS it
    /// must stay UIKit's Dynamic Type body font.
    ///
    /// Revert-check: pointing the iOS `PlatformFont` typealias anywhere but `UIFont` makes this
    /// fail.
    func testPlatformFontPreferredBody_onIOS_isUIFontPreferredBody() {
        XCTAssertTrue(PlatformFont.self == UIFont.self)
        XCTAssertEqual(
            PlatformFont.preferredFont(forTextStyle: .body),
            UIFont.preferredFont(forTextStyle: .body)
        )
    }

    /// Revert-check: changing the iOS branch of `PlatformSettingsURL.contactsAccess` makes this fail.
    func testContactsAccessSettingsURL_onIOS_isAppSettingsPage() {
        XCTAssertEqual(PlatformSettingsURL.contactsAccess, URL(string: UIApplication.openSettingsURLString))
    }

    /// Revert-check: swapping either iOS name in `PlatformNotificationNames` makes this fail.
    func testNotificationNames_onIOS_areUIKitNames() {
        XCTAssertEqual(PlatformNotificationNames.windowDidBecomeKey, UIWindow.didBecomeKeyNotification)
        XCTAssertEqual(
            PlatformNotificationNames.applicationDidBecomeActive,
            UIApplication.didBecomeActiveNotification
        )
    }

    /// iOS keeps ContactsUI's picker, so "Add to Existing Contact" and compose's contacts button
    /// stay.
    ///
    /// Revert-check: returning false from the iOS branch of `ContactsSheet.supportsContactPicker`
    /// makes this fail.
    func testContactsSheet_onIOS_supportsContactPicker() {
        XCTAssertTrue(ContactsSheet.supportsContactPicker)
    }
}
#endif
