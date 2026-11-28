import SwiftUI

/// The forwarded-message card's colors (`ForwardedMessageCard`), by whose bubble it sits on and
/// whether the person asked for more contrast (architecture review 2026-11,
/// gap-accessibility-architecture#3).
///
/// On the user's own blue bubble the card's secondary and tertiary lines are white at 0.82 and
/// 0.66 over a white 0.14 fill, below 3:1 for text of 11 to 13 points (4.5:1 is the bar). That
/// stays the standard look. With Increase Contrast every line is opaque, and the white fill that
/// lowered them gives way to a darkening one: the bubble's blue under it is lighter in dark mode
/// (iOS 27.0 resolves it to #5CB8FF there), and white on that blue alone is about 2.1:1, while
/// black at 0.4 over it brings white to about 5:1, and to about 8:1 on the light-mode blue. The
/// received card's colors are system colors that already adapt, so there only the extra
/// opacities go. Colors only: nothing here changes the card's layout or a row's height.
struct ForwardedMessageCardPalette: Equatable {
    let primaryText: Color
    /// The forwarded subject line.
    let subjectText: Color
    let secondaryText: Color
    /// The forwarded body's preview.
    let previewText: Color
    let tertiaryText: Color
    let cardBackground: Color
    let stroke: Color

    static func palette(isFromMe: Bool, contrast: ColorSchemeContrast) -> ForwardedMessageCardPalette {
        switch (isFromMe, contrast) {
        case (true, .increased):
            return ForwardedMessageCardPalette(
                primaryText: .white,
                subjectText: .white,
                secondaryText: .white,
                previewText: .white,
                tertiaryText: .white,
                cardBackground: Color.black.opacity(0.4),
                stroke: Color.white.opacity(0.6)
            )
        case (true, _):
            return ForwardedMessageCardPalette(
                primaryText: .white,
                subjectText: Color.white.opacity(0.92),
                secondaryText: Color.white.opacity(0.82),
                previewText: Color.white.opacity(0.82),
                tertiaryText: Color.white.opacity(0.66),
                cardBackground: Color.white.opacity(0.14),
                stroke: Color.white.opacity(0.12)
            )
        case (false, .increased):
            return ForwardedMessageCardPalette(
                primaryText: .primary,
                subjectText: .primary,
                secondaryText: Color.secondary,
                previewText: Color.secondary,
                tertiaryText: Color.secondary,
                cardBackground: Color.systemBackground.opacity(0.68),
                stroke: Color.primary.opacity(0.08)
            )
        case (false, _):
            return ForwardedMessageCardPalette(
                primaryText: .primary,
                subjectText: Color.primary.opacity(0.95),
                secondaryText: Color.secondary,
                previewText: Color.secondary.opacity(0.92),
                tertiaryText: Color.secondary.opacity(0.84),
                cardBackground: Color.systemBackground.opacity(0.68),
                stroke: Color.primary.opacity(0.08)
            )
        }
    }
}
