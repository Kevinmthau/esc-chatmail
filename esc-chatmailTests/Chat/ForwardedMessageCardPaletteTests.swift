import SwiftUI
import XCTest
@testable import esc_chatmail

/// The forwarded card's colors (architecture review 2026-11,
/// gap-accessibility-architecture#3). In the default plan and in `Mac.xctestplan`.
///
/// HONEST SCOPE: the palette, and on iOS its contrast against the bubble's own fill, resolved
/// through SwiftUI as the card is drawn. That the card reads `colorSchemeContrast` to choose it is
/// pinned from source (`DynamicTypeAndContrastSourceTests`); the review drew the card under
/// Increase Contrast.
final class ForwardedMessageCardPaletteTests: XCTestCase {
    /// The standard palette is the card's colors before the palette existed, field by field, on
    /// either bubble: nothing changes for a person who has not asked for more contrast.
    ///
    /// Revert-check: changing any standard value in
    /// `ForwardedMessageCardPalette.palette(isFromMe:contrast:)` (the sent secondary's 0.82,
    /// say) fails this.
    func testStandard_isTheCardsOldColorsFieldByField() {
        let sent = ForwardedMessageCardPalette.palette(isFromMe: true, contrast: .standard)
        XCTAssertEqual(sent.primaryText, .white)
        XCTAssertEqual(sent.subjectText, Color.white.opacity(0.92))
        XCTAssertEqual(sent.secondaryText, Color.white.opacity(0.82))
        XCTAssertEqual(sent.previewText, Color.white.opacity(0.82))
        XCTAssertEqual(sent.tertiaryText, Color.white.opacity(0.66))
        XCTAssertEqual(sent.cardBackground, Color.white.opacity(0.14))
        XCTAssertEqual(sent.stroke, Color.white.opacity(0.12))

        let received = ForwardedMessageCardPalette.palette(isFromMe: false, contrast: .standard)
        XCTAssertEqual(received.primaryText, .primary)
        XCTAssertEqual(received.subjectText, Color.primary.opacity(0.95))
        XCTAssertEqual(received.secondaryText, Color.secondary)
        XCTAssertEqual(received.previewText, Color.secondary.opacity(0.92))
        XCTAssertEqual(received.tertiaryText, Color.secondary.opacity(0.84))
        XCTAssertEqual(received.cardBackground, Color.systemBackground.opacity(0.68))
        XCTAssertEqual(received.stroke, Color.primary.opacity(0.08))
    }

    /// With Increase Contrast every line of the sent card is opaque white over a darkening fill.
    ///
    /// Revert-check: returning the standard sent palette for `.increased` in
    /// `ForwardedMessageCardPalette.palette(isFromMe:contrast:)` fails this.
    func testIncreased_sentCard_hasOpaqueWhiteLinesOverADarkeningFill() {
        let sent = ForwardedMessageCardPalette.palette(isFromMe: true, contrast: .increased)

        for line in [sent.primaryText, sent.subjectText, sent.secondaryText, sent.previewText, sent.tertiaryText] {
            XCTAssertEqual(line, .white)
        }
        XCTAssertEqual(sent.cardBackground, Color.black.opacity(0.4))
    }

    /// The received card's lines lose their extra opacities; the rest are system colors that
    /// already adapt.
    ///
    /// Revert-check: returning the standard received palette for `.increased` fails this.
    func testIncreased_receivedCard_linesAreTheSystemColorsWhole() {
        let received = ForwardedMessageCardPalette.palette(isFromMe: false, contrast: .increased)

        XCTAssertEqual(received.subjectText, .primary)
        XCTAssertEqual(received.previewText, Color.secondary)
        XCTAssertEqual(received.tertiaryText, Color.secondary)
        XCTAssertEqual(received.secondaryText, Color.secondary)
    }

    #if os(iOS)
    /// Under Increase Contrast every line of the sent card is at least 4.5:1 against what is
    /// under it (the card's fill over the bubble's own blue over the page), in light and dark
    /// mode: a clear fill left dark mode at about 2.1:1, because the bubble's blue is lighter there.
    ///
    /// Revert-check: `.clear` in place of `Color.black.opacity(0.4)` for the increased sent case
    /// in `ForwardedMessageCardPalette.palette(isFromMe:contrast:)` fails the dark-mode lines.
    func testIncreased_sentCardLines_reachFourPointFiveToOneInBothAppearances() {
        let palette = ForwardedMessageCardPalette.palette(isFromMe: true, contrast: .increased)
        for dark in [false, true] {
            let page = Self.resolve(Color.systemBackground, dark: dark)
            let bubble = Self.over(Self.resolve(MessageBubbleStyle.standard.bubbleBackground(isFromMe: true), dark: dark), page)
            let fill = Self.over(Self.resolve(palette.cardBackground, dark: dark), bubble)
            for (name, line) in [
                ("primary", palette.primaryText), ("subject", palette.subjectText), ("secondary", palette.secondaryText),
                ("preview", palette.previewText), ("tertiary", palette.tertiaryText)
            ] {
                let ratio = Self.contrast(Self.over(Self.resolve(line, dark: dark), fill), fill)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(dark ? "dark" : "light") \(name): \(ratio)")
            }
        }
    }

    private struct RGBA {
        var r: Double
        var g: Double
        var b: Double
        var a: Double
    }

    private static func resolve(_ color: Color, dark: Bool) -> RGBA {
        var environment = EnvironmentValues()
        environment.colorScheme = dark ? .dark : .light
        environment._colorSchemeContrast = .increased
        let resolved = color.resolve(in: environment)
        return RGBA(r: Double(resolved.red), g: Double(resolved.green), b: Double(resolved.blue), a: Double(resolved.opacity))
    }

    /// `top` composited over an opaque `bottom`.
    private static func over(_ top: RGBA, _ bottom: RGBA) -> RGBA {
        RGBA(
            r: top.r * top.a + bottom.r * (1 - top.a),
            g: top.g * top.a + bottom.g * (1 - top.a),
            b: top.b * top.a + bottom.b * (1 - top.a),
            a: 1
        )
    }

    /// The WCAG contrast ratio of two opaque sRGB colors.
    private static func contrast(_ a: RGBA, _ b: RGBA) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        func luminance(_ c: RGBA) -> Double { 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b) }
        let la = luminance(a)
        let lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
    #endif
}
