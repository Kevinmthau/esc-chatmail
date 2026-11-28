import XCTest
@testable import esc_chatmail

/// The stored `bodyText` is shown as ingest stored it: the reader's and the previews'
/// normalizer decode no quoted-printable (architecture review 2026-11, gap-mime-decoding-i18n#3).
/// Both normalizers QP-decoded it whenever it held `=\n`, `=3d`, `=3c` or `=3e`, in any case, so
/// a reset link's `?id=12345` became `?id`, U+0012, `345`, and a `=====` underline was joined to
/// the line after it, while the bubble beside it showed the text right.
final class PlainTextBodyNormalizerTests: XCTestCase {

    private let resetLink = "https://example.com/reset?id=12345&token=Ab"

    private var sample: String {
        "Reset your password: \(resetLink)\n\nRelease notes\n=====\nThe value is x =\nnext line\n"
    }

    /// Revert-check: putting the `looksQuotedPrintable` decode back in
    /// `PlainTextBodyNormalizer.normalizedPlainText` fails this test.
    func testCanonicalNormalizer_keepsQueryValuesUnderlinesAndTrailingEquals() throws {
        let normalized = try XCTUnwrap(CanonicalEmailContentLoader.normalizedMeaningfulPlainText(from: sample))
        assertKeepsTheText(normalized)
    }

    /// Revert-check: putting the `looksQuotedPrintable` decode back in
    /// `PlainTextBodyNormalizer.normalizedPlainText` fails this test, and so does giving
    /// `HTMLContentLoader` a normalizer of its own again with it.
    func testHTMLContentLoaderNormalizer_keepsQueryValuesUnderlinesAndTrailingEquals() throws {
        let loader = HTMLContentLoader(contentHandler: HTMLContentHandler(), sanitizer: .shared)
        let normalized = try XCTUnwrap(loader.normalizedMeaningfulPlainText(from: sample))
        assertKeepsTheText(normalized)
    }

    /// `=3D` in stored text is the sender's: a stored body is already transfer-decoded.
    ///
    /// Revert-check: putting the `looksQuotedPrintable` decode back in
    /// `PlainTextBodyNormalizer.normalizedPlainText` fails this test.
    func testNormalizers_leaveAnEncodedLookingSequenceAlone() throws {
        let text = "a=3Db and c=3Cd"
        XCTAssertEqual(CanonicalEmailContentLoader.normalizedMeaningfulPlainText(from: text), text)
    }

    private func assertKeepsTheText(_ normalized: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(normalized.contains(resetLink), normalized, file: file, line: line)
        XCTAssertTrue(normalized.contains("Release notes\n====="), normalized, file: file, line: line)
        XCTAssertTrue(normalized.contains("x =\nnext line"), normalized, file: file, line: line)
        XCTAssertFalse(normalized.unicodeScalars.contains { $0.value == 0x12 }, normalized, file: file, line: line)
    }
}
