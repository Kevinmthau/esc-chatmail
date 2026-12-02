import SwiftUI

/// The text sizes of a row in the Participants sheet (`ParticipantRow`), as values, so each
/// platform's are pinned apart (`ParticipantRowMetricsTests`).
///
/// The iPhone's are the system's body and caption styles, 17 and 12 points at the default text
/// size, and follow Dynamic Type. On the Mac the body style is 13 points, the size of the
/// sidebar's names, and names at that size read too large in the sheet (Kevin, 2026-12-02), so
/// the Mac's name takes `.callout`, 12 points there: one step down, still two points above the
/// 10-point address. 11 points (`.subheadline`, the chat header capsule's size) was drawn beside
/// it and left the name only a point above its address.
enum ParticipantRowMetrics {
    #if os(macOS)
    static let nameFont: Font = .callout
    #else
    static let nameFont: Font = .body
    #endif
    static let emailFont: Font = .caption
}
