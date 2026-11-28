import SwiftUI

/// Says `prefix` (`MessageRowAccessibilityPolicy.labelPrefix`) before one element's own label,
/// the row's lead element's (architecture review 2026-11, gap-accessibility-architecture#1).
/// Applied to the row's possible leads alike, with `nil` on every one but the lead, so which
/// element leads is a value and never a change of the view's structure.
///
/// Through `accessibilityLabel(content:)`, which keeps the element's own label, traits, hint and
/// activation after the prefix: on iOS 18 and later and on the Mac. iOS 17 has no way to add to a
/// label short of replacing it, so there it adds nothing, and the parts the prefix would say stay
/// their own elements (`MessageRowAccessibilityPolicy.saysPrefix`). The availability branch is
/// fixed for the process, so it never changes a mounted row's structure.
struct MessageRowAccessibilityLabel: ViewModifier {
    let prefix: String?

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.accessibilityLabel { label in
                if let prefix, !prefix.isEmpty {
                    Text(prefix)
                }
                label
            }
        } else {
            content
        }
    }
}
