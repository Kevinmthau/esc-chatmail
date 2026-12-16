#if os(iOS)
import CoreData
import SwiftUI
import UIKit
import XCTest
@testable import esc_chatmail

/// The verification code's card as `EmailContentSection` mounts it: two controls, one that copies
/// and one that opens the email, each an element of its own for VoiceOver
/// (`docs/contracts/accessibility.md`), and no change of height when it says "Copied".
///
/// HONEST SCOPE: the copy is a closure the test is handed, so nothing here writes to a
/// pasteboard, and the controls are activated as VoiceOver does it, not touched.
@MainActor
final class VerificationCodePreviewCardHostedTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!

    private final class Events {
        var copied: [String] = []
        var opened: [EmailReaderOpenSource] = []
    }

    override func setUp() async throws {
        try await super.setUp()
        stack = TestCoreDataStack()
        context = stack.makeMainQueueViewContext()
        try enableHostedAccessibility()
    }

    override func tearDown() async throws {
        context = nil
        stack = nil
        try await super.tearDown()
    }

    /// Copying puts the pasted form on the clipboard and opens nothing; the rest of the card opens
    /// the email and copies nothing. The row's prefix is said once, on the card's first control.
    ///
    /// Revert-checks: wrapping the card in a Button like the other cards, calling `onOpen` from
    /// `copy`, and passing `model.code` to `copyText`, each fail this.
    func testCard_copiesWithoutOpening_andOpensWithoutCopying() async throws {
        let events = Events()
        let host = try mount(events: events)
        let elements = await cardElements(in: host)
        let dump = elements.map(\.descriptionWithAncestry).joined(separator: "\n")

        XCTAssertEqual(elements.map(\.label), [
            "Example Magazine, 7:44 AM, Sign-in code, from Example Magazine, Works for 10 minutes",
            "Copy code"
        ], dump)
        guard elements.count == 2 else { return }
        XCTAssertEqual(elements[0].hint, "Opens the full original email")
        XCTAssertEqual(elements[1].value, "482 913")
        XCTAssertTrue(elements.allSatisfy { $0.traits.contains(.button) }, dump)

        XCTAssertTrue(elements[1].activate())
        XCTAssertEqual(events.copied, ["482913"])
        XCTAssertEqual(events.opened, [])

        XCTAssertTrue(elements[0].activate())
        XCTAssertEqual(events.copied, ["482913"])
        XCTAssertEqual(events.opened, [.previewCard])
    }

    /// A transcript row keeps its height: the card says "Copied" in the space "Copy" had, then
    /// offers the copy again.
    ///
    /// Revert-check: deleting `showsCopied = true`, or the `.task(id: copyCount)`, from the card.
    func testCard_saysCopiedForAMoment_atTheSameHeight() async throws {
        let events = Events()
        let host = try mount(events: events)
        let before = await cardElements(in: host)
        let height = host.sizeThatFits(in: CGSize(width: 300, height: 1000)).height
        XCTAssertTrue(try XCTUnwrap(before.last).activate())

        let copied = await hostedAccessibilityElements(in: host.view) { $0.contains { $0.label == "Copied" } }
        XCTAssertTrue(copied.contains { $0.label == "Copied" })
        XCTAssertEqual(host.sizeThatFits(in: CGSize(width: 300, height: 1000)).height, height, accuracy: 0.5)

        let after = await hostedAccessibilityElements(in: host.view, timeout: 10) { $0.contains { $0.label == "Copy code" } }
        XCTAssertTrue(after.contains { $0.label == "Copy code" })
    }

    /// Every other card is one button, and says the row's prefix before its own label.
    ///
    /// Revert-check: the `MessageRowAccessibilityLabel` after `openingCard(for:)` in
    /// `EmailContentSection.previewView`.
    func testOrdinaryCard_saysTheRowsPrefixOnItsOneButton() async throws {
        let events = Events()
        let link = SharedLinkPreviewModel(
            title: "The Harbor Bridge Vote Is Over",
            pageURL: "https://www.example-times.com/bridge.html",
            sourceLabel: "example-times.com",
            excerpt: nil,
            imageURL: nil,
            note: nil
        )
        let host = try mount(events: events, preview: .sharedLink(link))
        let elements = await hostedAccessibilityElements(in: host.view, timeout: 5) {
            $0.contains { $0.label.contains("Shared link") }
        }

        XCTAssertEqual(elements.map(\.label), [
            "Example Magazine, 7:44 AM, Shared link: The Harbor Bridge Vote Is Over, example-times.com"
        ])
        XCTAssertEqual(elements.first?.activate(), true)
        XCTAssertEqual(events.opened, [.previewCard])
    }

    /// The code is scaled down only where it is too wide, never because the card was offered less
    /// height than it wants.
    ///
    /// Revert-check: the `fixedSize` after `minimumScaleFactor` in `codeField`.
    func testCard_offeredLittleHeight_keepsItsCodeFullSize() {
        let host = UIHostingController(rootView: VerificationCodePreviewCard(
            model: model,
            accessibilityPrefix: nil,
            onOpen: {},
            copyText: { _ in }
        ))
        host.safeAreaRegions = []

        XCTAssertEqual(
            host.sizeThatFits(in: CGSize(width: 280, height: 60)).height,
            host.sizeThatFits(in: CGSize(width: 280, height: 1000)).height,
            accuracy: 0.5
        )
    }

    private let model = VerificationCodePreviewModel(
        title: "Sign-in code",
        code: "482 913",
        copyText: "482913",
        lifetime: "Works for 10 minutes",
        sourceLabel: VerificationCodeFixture.senderName
    )

    private func cardElements(in host: UIHostingController<some View>) async -> [HostedAccessibilityElement] {
        await hostedAccessibilityElements(in: host.view, timeout: 5) { $0.contains { $0.label == "Copy code" } }
    }

    private func mount(
        events: Events,
        preview: EmailPreviewRenderModel? = nil
    ) throws -> UIHostingController<some View> {
        let message = MessageBuilder()
            .withId("verification-code-\(UUID().uuidString)")
            .withSubject(VerificationCodeFixture.subject)
            .withSender(email: VerificationCodeFixture.senderEmail, name: VerificationCodeFixture.senderName)
            .build(in: context)
        let preview = preview ?? .verificationCode(model)
        let host = try mountInTestWindow(
            EmailContentSection(
                message: ChatMessageRowModelMapper.map(message),
                onOpenFullMessage: { events.opened.append($0) },
                originalEmailSourceWarmer: InertSourceWarmer(),
                fullEmailOpener: InertFullEmailOpener(),
                sourceRevision: 0,
                transcriptWidth: 300,
                accessibilityPrefix: "Example Magazine, 7:44 AM",
                copyText: { events.copied.append($0) },
                heightMemo: EmailPreviewCardHeightMemo(),
                loadPreview: { _ in preview }
            )
            .frame(width: 300)
            .environment(\.managedObjectContext, context)
        )
        addTeardownBlock { @MainActor in
            host.view.window?.rootViewController = nil
        }
        return host
    }
}

private final class InertFullEmailOpener: FullEmailOpening {
    func preparedOpenArtifact(
        request: OriginalEmailWarmRequest,
        message: Message?,
        width: CGFloat?
    ) -> EmailReaderPreparedArtifact? {
        nil
    }

    func warm(request: OriginalEmailWarmRequest, message: Message?) async {}

    func prewarmOnOpen(message: Message) {}
}

private struct InertSourceWarmer: OriginalEmailSourceWarming {
    func warmOriginalEmailSource(request: OriginalEmailWarmRequest) async {}
}
#endif
