import XCTest
@testable import esc_chatmail

/// What only source shows of the transcript row's accessibility (architecture review 2026-11,
/// gap-accessibility-architecture#1): the iOS 17 path, which no runtime here can run, and the
/// inputs of the row's prefix. Where the prefix lands and that every control stays its own
/// element is read from the iOS tree (`MessageRowAccessibilityHostedTests`).
///
/// HONEST SCOPE: this reads source text. The Mac's tree cannot be read in its test host, and
/// iOS 17 was not run.
final class MessageRowAccessibilitySourceTests: XCTestCase {
    /// Below iOS 18 nothing is added and nothing is hidden: the parts the prefix says stay the
    /// elements they were, because custom content is spoken only from the More Content rotor. Not
    /// even `.accessibilityHidden(false)` is applied there, which would un-hide a child's own hide.
    ///
    /// Revert-check: `.accessibilityHidden(true)` in place of the
    /// `MessageRowPrefixedPartHidden` modifier after `senderNameView` in `MessageBubble` fails the
    /// count; `content.accessibilityHidden(isHidden)` in `MessageRowPrefixedPartHidden`'s `else`
    /// fails the hiding pin; adding `accessibilityCustomContent` to
    /// `MessageRowAccessibilityLabel`'s `else` fails the last.
    func testBelowIOS18_nothingIsHiddenAndNothingAdded() throws {
        let bubble = try repositorySource("esc-chatmail/Views/Chat/MessageBubble.swift")
        let label = try repositorySource("esc-chatmail/Views/Chat/MessageRowAccessibilityLabel.swift")
        let hiding = try repositorySource("esc-chatmail/Views/Chat/MessageRowPrefixedPartHidden.swift")

        XCTAssertTrue(bubble.contains(
            "let hidesPrefixedParts = MessageRowAccessibilityPolicy.saysPrefix\n"
                + "            && (attachmentsLead || content.drawsAnElement)\n"
        ))
        XCTAssertEqual(
            bubble.components(separatedBy: ".modifier(MessageRowPrefixedPartHidden(isHidden: hidesPrefixedParts))").count - 1,
            4,
            "The avatar, the sender's name, the subject and the metadata line"
        )
        XCTAssertFalse(bubble.contains(".accessibilityHidden("))
        XCTAssertTrue(hiding.contains("        } else {\n            content\n        }\n"))
        XCTAssertTrue(label.contains("        } else {\n            content\n        }\n"))
        XCTAssertFalse(label.contains("accessibilityCustomContent"))
    }

    /// The prefix is built from the speaker, the status line, the drawn time and the drawn
    /// subject, and from no body field.
    ///
    /// Revert-check: passing a body field (`message.bodyText`, say) into
    /// `MessageRowAccessibilityPolicy.labelPrefix` in `MessageBubble` fails this.
    func testBubblePrefix_isBuiltFromNoBodyField() throws {
        let bubble = try repositorySource("esc-chatmail/Views/Chat/MessageBubble.swift")
        let start = try XCTUnwrap(bubble.range(of: "let accessibilityPrefix = MessageRowAccessibilityPolicy.labelPrefix("))
        let end = try XCTUnwrap(bubble.range(of: "\n        )\n        // The lead is", range: start.upperBound..<bubble.endIndex))
        let call = bubble[start.lowerBound..<end.upperBound]

        for contentField in ["bodyText", "chatPreviewText", "snippet", "fullTextContent", "fallbackPreviewText"] {
            XCTAssertFalse(call.contains(contentField), "\(contentField) in \(call)")
        }
        XCTAssertTrue(call.contains("time: style.showsTimestampUnderBubble ? TimestampFormatter.format(message.internalDate) : nil,"))
    }
}
