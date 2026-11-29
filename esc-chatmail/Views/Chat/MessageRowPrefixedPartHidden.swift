import SwiftUI

/// Hides a part of a transcript row that the row's prefix says (the avatar, the sender's name,
/// the subject, the time line) where a prefix is said: iOS 18 and later and the Mac
/// (`MessageRowAccessibilityPolicy.saysPrefix`; architecture review 2026-11,
/// gap-accessibility-architecture#1).
///
/// Below iOS 18 it applies nothing at all, not even `.accessibilityHidden(false)`, which is no
/// no-op: it un-hides a child's own `.accessibilityHidden(true)`. Where a prefix is said it passes
/// `isHidden` on, false for a row with no lead element (`MessageBubble`), so a hide added later
/// inside one of these parts would be undone on such a row; none of them hides a child today. The
/// availability branch is fixed for the process, so it never changes a mounted row's structure.
struct MessageRowPrefixedPartHidden: ViewModifier {
    let isHidden: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.accessibilityHidden(isHidden)
        } else {
            content
        }
    }
}
