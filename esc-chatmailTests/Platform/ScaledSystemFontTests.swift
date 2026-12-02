#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import esc_chatmail

/// `scaledSystemFont` scales (architecture review 2026-11, gap-accessibility-architecture#3): at
/// the default text size it is the fixed font it replaced, and at the largest accessibility size
/// it is taller than that font. Measured on mounted text.
///
/// HONEST SCOPE: the modifier, mounted alone. No view takes it today: the compose sheets'
/// fields scaled from 18 points through it until they took `.body` (2026-12-01, pinned from
/// source by `DynamicTypeAndContrastSourceTests`); it stays the way a view built with its
/// memberwise initializer scales a fixed size.
@MainActor
final class ScaledSystemFontTests: XCTestCase {
    /// Revert-check: a plain `private var size: CGFloat` in place of `@ScaledMetric` in
    /// `ScaledSystemFont` fails the second assertion.
    func testScaledSystemFont_isTheFixedFontAtTheDefaultSizeAndTallerAtTheLargest() throws {
        let fixedAtDefault = try height(of: Text("To:").font(.system(size: 18)), at: .large)
        let scaledAtDefault = try height(of: Text("To:").scaledSystemFont(size: 18), at: .large)
        let fixedAtLargest = try height(of: Text("To:").font(.system(size: 18)), at: .accessibility5)
        let scaledAtLargest = try height(of: Text("To:").scaledSystemFont(size: 18), at: .accessibility5)

        XCTAssertEqual(scaledAtDefault, fixedAtDefault, accuracy: 0.5)
        XCTAssertGreaterThan(scaledAtLargest, fixedAtLargest + 10, "fixed \(fixedAtLargest), scaled \(scaledAtLargest)")
    }

    private func height<V: View>(of view: V, at size: DynamicTypeSize) throws -> CGFloat {
        let host = try mountInTestWindow(
            view
                .fixedSize()
                .environment(\.dynamicTypeSize, size)
        )
        return host.sizeThatFits(in: CGSize(width: 1_000, height: 1_000)).height
    }
}
#endif
