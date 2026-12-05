#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import esc_chatmail

@MainActor
final class CachedAsyncImageHostedTests: XCTestCase {
    func testCachedAsyncImage_mountWithImageData_neverShowsPlaceholder() async throws {
        let data = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }.pngData()!
        var placeholders = 0
        var markerAppeared = false
        let host = UIHostingController(rootView: VStack {
            CachedAsyncImage(imageData: data, size: 40) {
                Color.gray.onAppear { placeholders += 1 }
            }
            Color.clear.frame(width: 1, height: 1).onAppear { markerAppeared = true }
        })
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let deadline = Date().addingTimeInterval(5)
        while !markerAppeared && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(markerAppeared, "The hosted view did not appear")
        XCTAssertEqual(placeholders, 0)
    }
}
#endif
