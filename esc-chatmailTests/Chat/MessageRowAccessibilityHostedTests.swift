#if os(iOS)
import CoreData
import SwiftUI
import UIKit
import os
import XCTest
@testable import esc_chatmail

/// What VoiceOver is given for transcript rows, read from real `MessageBubble`s mounted with the
/// test host's accessibility runtime switched on (`HostedAccessibility`; architecture review
/// 2026-11, gap-accessibility-architecture#1): every control of a row is its own element with its
/// own activation, and the row's prefix (sender, send state, time, subject) is said once, on the
/// row's first element. A column combined into one element, as this line first had it, took the
/// first button's label and activation alone and turned the rest into custom actions.
///
/// Each bubble is mounted as the transcript mounts it, inside a row with a context menu, over
/// this suite's own store: its sender and content loads are a mock loader, its attachments'
/// downloader asks a `MockGmailAPIClient`, and Contacts are not read.
///
/// HONEST SCOPE: the tree an assistive client is handed, on the iOS 27.0 simulator; nothing is
/// spoken. What a row's context menu offers is not in the tree (VoiceOver reaches it by its
/// own long-press gesture), and the Mac's tree cannot be read in its test host.
@MainActor
final class MessageRowAccessibilityHostedTests: XCTestCase {
    private var fixture: Fixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try Fixture(test: self)
        try enableHostedAccessibility()
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    /// A text row is one element: the prefix, then its text; double-tap opens the reader; no
    /// custom action repeats the text.
    ///
    /// Revert-check: deleting the `.modifier(MessageRowAccessibilityLabel(...))` after
    /// `textBubble(text: text)` (the no-card branch) in `MessageContentView` fails the label.
    func testTextRow_isOneElementWithThePrefixThenItsText() async throws {
        let message = fixture.message(id: "text", subject: "Plans", body: "Lunch at noon?")
        let row = try await mount(message, senderName: "Alice Contact")

        XCTAssertEqual(row.elements.map(\.label), ["Alice Contact, \(fixture.time(message)), Plans, Lunch at noon?"],
                       row.dump)
        guard let bubble = row.elements.first, row.elements.count == 1 else { return }
        XCTAssertTrue(bubble.traits.contains(.button), row.dump)
        XCTAssertEqual(bubble.hint, "Opens the full original email")
        XCTAssertEqual(bubble.customActionNames, [], row.dump)
        XCTAssertTrue(bubble.activate())
        XCTAssertEqual(row.events.opened, [.textBubble])
    }

    /// The user's own newest row says "You" and "Sent".
    ///
    /// Revert-check: dropping `statusLabel: statusLine?.label` from the prefix in `MessageBubble`
    /// fails this.
    func testOwnSentRow_saysYouAndSent() async throws {
        let message = fixture.message(id: "own", subject: "Re: Plans", body: "Sounds good", fromMe: true)
        let row = try await mount(message, isNewest: true)

        XCTAssertEqual(row.elements.map(\.label), ["You, Sent, \(fixture.time(message)), Re: Plans, Sounds good"], row.dump)
    }

    /// An image with text: the image leads, with the prefix, and stays the image's own element;
    /// the text is an element of its own whose double-tap opens the reader.
    ///
    /// Revert-checks, each run: `.accessibilityElement(children: .combine)` back on the bubble's
    /// column in `MessageBubble` fails the element count; `prefix: accessibilityPrefix` in place of
    /// `attachmentsLead ? nil : accessibilityPrefix` for the content fails the text's label.
    func testImageWithTextRow_eachIsItsOwnElement_theImageLeads() async throws {
        let message = fixture.message(id: "image", subject: "Photo", body: "Look at this")
        fixture.attach(to: message, filename: "beach.jpg", failed: false)
        let row = try await mount(message, senderName: "Alice Contact", until: { $0.contains { $0.label == "Look at this" } })

        // The image's label may end with its download state ("In progress"): its file is not on
        // disk here, so it is fetched again, from a mock.
        XCTAssertEqual(row.elements.count, 2, row.dump)
        guard row.elements.count == 2 else { return }
        XCTAssertTrue(row.elements[0].label.hasPrefix("Alice Contact, \(fixture.time(message)), Photo, beach.jpg"), row.dump)
        XCTAssertEqual(row.elements[1].label, "Look at this", row.dump)
        XCTAssertTrue(row.elements[1].activate())
        XCTAssertEqual(row.events.opened, [.textBubble])
    }

    /// Two images and no text: the prefix is said once, on the first image, and the second is
    /// its own element with its own name.
    ///
    /// The images' files are not on disk here, so each cell downloads its image again, from a
    /// mock, and while it does a cell's name is its spinner's ("In progress"): read then, on
    /// CI's iOS 26, the first cell said "Trip, In progress". So the labels are read once no cell
    /// is downloading.
    ///
    /// Revert-check: `prefix: leadAccessibilityPrefix` for every cell in `AttachmentGrid` (in
    /// place of the first cell's alone) fails this. A label on the grid as a whole reached no
    /// cell at all (measured), which is why the prefix goes into the grid.
    func testTwoImagesNoText_onlyTheFirstImageLeads() async throws {
        let message = fixture.message(id: "two-images", subject: "Trip", body: "")
        fixture.attach(to: message, filename: "first.jpg", failed: false)
        fixture.attach(to: message, filename: "second.jpg", failed: false)
        let row = try await mount(message, senderName: "Alice Contact", until: { elements in
            elements.count >= 2 && !elements.contains { $0.label.contains(Self.downloadingLabel) }
        })

        // The grid names its cells "Photo", not by file (as before this change).
        XCTAssertEqual(row.elements.map(\.label), ["Alice Contact, \(fixture.time(message)), Trip, Photo", "Photo"], row.dump)
    }

    /// A row with no element to carry the prefix (its only attachment a collapsed inline image,
    /// and no text) keeps its subject and its time as elements of their own, as on main: hidden,
    /// they left the row with nothing to read.
    ///
    /// Revert-check: `let hidesPrefixedParts = MessageRowAccessibilityPolicy.saysPrefix` (with no
    /// lead check) in `MessageBubble` fails this.
    func testRowWithNoLeadElement_keepsItsSubjectAndTime() async throws {
        fixture = try Fixture(test: self, downloaderSeesTheStore: false)
        let message = fixture.message(id: "inline-only", subject: "Inline photo", body: "")
        fixture.attachCollapsedInlineImage(to: message)
        let time = fixture.time(message)
        let row = try await mount(message, senderName: "Alice Contact", waitsForTheSpeaker: false, until: { elements in
            elements.contains { $0.label == "Inline photo" } && elements.contains { $0.label.contains(time) }
        })

        XCTAssertTrue(row.elements.contains { $0.label == "Inline photo" }, row.dump)
        XCTAssertTrue(row.elements.contains { $0.label.contains(time) }, row.dump)
        XCTAssertFalse(row.elements.contains { $0.label.hasPrefix("Alice Contact") }, "Nothing carries a prefix: \(row.dump)")
    }

    /// A row whose only attachment is a collapsed inline image, with text, leads with its text:
    /// the image draws no element, so the text carries the prefix and the parts it says are
    /// hidden.
    ///
    /// Revert-check: deleting `|| resolvedVisibleText.map { !$0.isEmpty } == true` from
    /// `MessageContentView.drawsAnElement` fails this (the subject is its own element again).
    func testCollapsedInlineImageWithText_theTextLeads() async throws {
        fixture = try Fixture(test: self, downloaderSeesTheStore: false)
        let message = fixture.message(id: "inline-text", subject: "Inline note", body: "See below")
        fixture.attachCollapsedInlineImage(to: message)
        let row = try await mount(message, senderName: "Alice Contact", until: { elements in
            elements.contains { $0.label.hasSuffix("See below") }
        })

        XCTAssertEqual(row.elements.map(\.label), ["Alice Contact, \(fixture.time(message)), Inline note, See below"],
                       row.dump)
    }

    /// The attachment count a row shows where it draws no grid is one element, so a prefix put on
    /// it is said once.
    ///
    /// Revert-check: deleting `.accessibilityElement(children: .combine)` from
    /// `AttachmentIndicator` fails this.
    func testAttachmentIndicator_isOneElement_thatSaysThePrefixOnce() async throws {
        let host = try mountInTestWindow(
            AttachmentIndicator(count: 2)
                .modifier(MessageRowAccessibilityLabel(prefix: "Alice Contact, Trip"))
                .frame(width: 402, height: 200)
        )
        addTeardownBlock { @MainActor in
            host.view.window?.rootViewController = nil
        }
        let elements = await hostedAccessibilityElements(in: host.view) { !$0.isEmpty }
        let dump = elements.map(\.descriptionWithAncestry).joined(separator: "\n")

        XCTAssertEqual(elements.map(\.label), ["Alice Contact, Trip, 2 attachments"], dump)
    }

    /// A failed image keeps its Retry as its own action, named.
    ///
    /// Revert-check: deleting `.accessibilityLabel("Retry")` from `AttachmentStatusIcon` fails
    /// this ("Exclamation Mark In A Filled Circle").
    func testFailedImageWithTextRow_offersRetry() async throws {
        let message = fixture.message(id: "failed", subject: "Failed photo", body: "Another one")
        fixture.attach(to: message, filename: "cliff.jpg", failed: true)
        let row = try await mount(message, senderName: "Alice Contact", until: { $0.contains { $0.label == "Another one" } })

        XCTAssertTrue(
            row.elements.first?.label.hasPrefix("Alice Contact, \(fixture.time(message)), Failed photo, cliff.jpg") == true,
            row.dump
        )
        let retryNamed = row.elements.contains { $0.label == "Retry" || $0.customActionNames.contains("Retry") }
        XCTAssertTrue(retryNamed, row.dump)
        XCTAssertFalse(row.elements.contains { $0.customActionNames.contains { $0.contains("Exclamation") } }, row.dump)
        XCTAssertEqual(row.elements.last?.label, "Another one", row.dump)
    }

    /// Text and a shared-document card: the text leads; the card stays a button of its own that
    /// opens its link.
    ///
    /// Revert-check: deleting the `.modifier(MessageRowAccessibilityLabel(...))` after
    /// `textBubble(text: text)` in the card branch of `MessageContentView` fails the label.
    func testTextWithSharedDocumentCard_theCardIsItsOwnButton() async throws {
        let body = "Folder https://drive.google.com/drive/folders/abc123XYZ and notes"
        let message = fixture.message(id: "card", subject: "Files", body: body)
        let links = SharedDocumentLinkExtractor.extract(from: ["https://drive.google.com/drive/folders/abc123XYZ"])
        let row = try await mount(
            message,
            senderName: "Alice Contact",
            content: MessageBubbleContentResult(
                fullTextContent: body,
                hasRichHTMLContent: false,
                sharedDocumentLinks: links,
                forwardedDisplayContent: nil,
                htmlAnalysis: .placeholder(hasHTMLSource: false)
            ),
            until: { $0.count >= 2 }
        )

        XCTAssertEqual(row.elements.map(\.label), [
            "Alice Contact, \(fixture.time(message)), Files, Folder and notes",
            "Open Google Drive Folder"
        ], row.dump)
        guard row.elements.count == 2 else { return }
        XCTAssertTrue(row.elements[0].activate())
        XCTAssertEqual(row.events.opened, [.textBubble])
        XCTAssertTrue(row.elements[1].traits.contains(.button), row.dump)
    }

    /// The Mac's style draws no time under the bubble, so the prefix says none: the Mac's time
    /// is its time line and its tooltip, which is the bubble's hint.
    ///
    /// Revert-check: `TimestampFormatter.format(message.internalDate)` in place of the
    /// `showsTimestampUnderBubble` choice in `MessageBubble` fails this.
    func testMacStyleRow_saysNoTimeInItsPrefix() async throws {
        let message = fixture.message(id: "mac", subject: "Team", body: "Standup moved")
        let row = try await mount(message, senderName: "Bob Contact", style: .mac)

        XCTAssertEqual(row.elements.first { $0.label.contains("Standup moved") }?.label, "Bob Contact, Team, Standup moved", row.dump)
    }

    func testGroupRow_senderLookupGated_keepsOneHeight() async throws {
        let message = fixture.message(id: "group-seed", subject: "Re: Update", body: "Hello team")
        let loader = GatedMessageBubbleLoader(
            senderResults: [MessageBubbleSenderResult(name: "Alice Contact", avatarURL: nil, imageData: nil)],
            contentResults: [], gatedCallIndex: 1
        )
        let row = ChatMessageRowModelMapper.map(message)
        let host = UIHostingController(rootView: probe(row, loader: loader, isOneToOne: false))
        host.safeAreaRegions = []
        let before = host.sizeThatFits(in: CGSize(width: 370, height: 1000)).height
        let window = try makeTestHostWindow()
        window.rootViewController = host
        window.isHidden = false
        addTeardownBlock { @MainActor in window.isHidden = true; window.rootViewController = nil }
        let entered = await loader.waitForSenderGateEntry()
        XCTAssertTrue(entered)
        let firstElements = await hostedAccessibilityElements(in: host.view) { $0.contains { $0.label.contains("Hello team") } }
        XCTAssertTrue(firstElements.contains { $0.label.contains("Alice Header") })
        await loader.release()
        let settled = await hostedAccessibilityElements(in: host.view) { $0.contains { $0.label.contains("Alice Contact") } }
        XCTAssertFalse(settled.isEmpty)
        let after = host.sizeThatFits(in: CGSize(width: 370, height: 1000)).height
        print("Synthetic group row heights: first=\(before), settled=\(after)")
        XCTAssertEqual(before, after, accuracy: 0.5)
    }

    func testReceivedForward_memoFilled_firstTreeHasCardNotLoading() async throws {
        let message = fixture.message(id: "forward-warm", subject: "Fwd: Synthetic plan", body: """
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: Synthetic plan

        Synthetic details.
        """)
        let parses = OSAllocatedUnfairLock(initialState: (main: 0, background: 0))
        let observer = NotificationCenter.default.addObserver(forName: ForwardedRowSummary.didParse, object: nil, queue: nil) { _ in
            parses.withLock { if Thread.isMainThread { $0.main += 1 } else { $0.background += 1 } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await VirtualScrollState.warmRowMemos([message.objectID], in: fixture.stack.newBackgroundContext())
        let row = ChatMessageRowModelMapper.map(message)
        let loader = GatedMessageBubbleLoader(senderResults: [], contentResults: [], gatedCallIndex: 1)
        let host = try mountProbe(row, loader: loader)
        let entered = await loader.waitForGateEntry()
        XCTAssertTrue(entered)
        let elements = await hostedAccessibilityElements(in: host.view) { !$0.isEmpty }
        let labels = elements.map(\.label).joined(separator: " | ")
        XCTAssertTrue(labels.contains("Forwarded message"), labels)
        XCTAssertTrue(labels.contains("Synthetic plan"), labels)
        XCTAssertFalse(labels.contains("Loading"), labels)
        XCTAssertEqual(parses.withLock { $0.background }, 1)
        XCTAssertEqual(parses.withLock { $0.main }, 0)
        print("Synthetic forward parse counts: warm=\(parses.withLock { $0.background }), main=\(parses.withLock { $0.main })")
        await loader.release()
    }

    func testInviteRow_analysisUnresolved_noICSNoSubjectNoDownload() async throws {
        let subject = "Invitation: Synthetic planning"
        let message = fixture.message(id: "invite-hold", subject: subject, body: """
        Please join the synthetic planning session.

        Invitation from Google Calendar
        Synthetic planning
        When
        Friday Apr 24, 2026 • 5:30pm – 6:30pm (Eastern Time - New York)
        Guests
        person@example.test
        """)
        message.bodyStorageURI = "synthetic-unavailable-html"
        let attachment = AttachmentBuilder().withId("invite-ics-\(UUID().uuidString)")
            .withFilename("invite.ics").withMimeType("text/calendar").withByteSize(2048)
            .queued().forMessage(message).build(in: fixture.context)
        message.hasAttachments = true
        try fixture.context.save()
        let analysis = MessageBubbleHTMLAnalysis(hasHTMLSource: true, referencedInlineContentIDs: [],
            nonDisplayableInlineContentIDs: [], supportsCalendarInvitePreviewCard: true)
        let result = MessageBubbleContentResult(fullTextContent: nil, hasRichHTMLContent: false,
            sharedDocumentLinks: [], forwardedDisplayContent: nil, htmlAnalysis: analysis)
        let loader = GatedMessageBubbleLoader(
            senderResults: [MessageBubbleSenderResult(name: "Alice Ready", avatarURL: nil, imageData: nil)],
            contentResults: [result], gatedSenderCallIndex: 1, gatedContentCallIndex: nil)
        await VirtualScrollState.warmRowMemos([message.objectID], in: fixture.stack.newBackgroundContext())
        let row = ChatMessageRowModelMapper.map(message)
        XCTAssertTrue(row.storedTextBuildsInviteCard)
        let heightKey = EmailPreviewCardHeightMemo.Key(messageID: row.id, transcriptWidth: 370)
        let memo = EmailPreviewCardHeightMemo.shared
        XCTAssertNil(memo.height(for: heightKey))
        let host = try mountProbe(row, loader: loader)
        let entered = await loader.waitForSenderGateEntry()
        XCTAssertTrue(entered)
        let first = await hostedAccessibilityElements(in: host.view) { !$0.isEmpty }
        let labels = first.map(\.label)
        XCTAssertFalse(labels.contains { $0.contains("invite.ics") }, "\(labels)")
        let previewLabel = "Email preview: \(subject)"
        XCTAssertFalse(labels.contains { exposesInviteSubject($0, subject: subject, previewLabel: previewLabel) }, "\(labels)")
        XCTAssertTrue(labels.contains { $0.contains("Please join the synthetic planning session") }, "\(labels)")
        XCTAssertEqual(fixture.api.getAttachmentCallCountSnapshot(), 0)
        XCTAssertEqual(attachment.state, .queued)
        // The missing HTML falls back to an HTML snapshot. Its button label can appear while
        // rendering is pending. Metadata confirms a snapshot, then the height memo and frame
        // confirm that its completed image has reached the mounted layout.
        let snapshot = await waitForSnapshot(messageID: row.id)
        let snapshotHeight = try XCTUnwrap(snapshot?.displayHeight)
        let ready = await hostedAccessibilityElements(in: host.view) { elements in
            guard let height = memo.height(for: heightKey),
                  let preview = elements.first(where: { $0.label.hasSuffix(previewLabel) }) else { return false }
            return abs(preview.object.accessibilityFrame.height - height) < 0.5 &&
                abs(height - CGFloat(snapshotHeight)) < 0.5
        }
        let preview = try XCTUnwrap(ready.first { $0.label.hasSuffix(previewLabel) })
        let previewHeight = try XCTUnwrap(memo.height(for: heightKey))
        XCTAssertEqual(preview.object.accessibilityFrame.height, previewHeight, accuracy: 0.5)
        let contentLoaded = await waitForContentLoad(loader)
        XCTAssertTrue(contentLoaded)
        let firstHeight = host.sizeThatFits(in: CGSize(width: 370, height: 1000)).height
        XCTAssertEqual(fixture.api.getAttachmentCallCountSnapshot(), 0)
        XCTAssertEqual(attachment.state, .queued)
        await loader.release()
        // Content has already returned, so the sender's publication and analysis commit occur
        // in the same main-actor turn. Its changed name marks that commit in the mounted tree.
        let settled = await hostedAccessibilityElements(in: host.view) {
            $0.contains { $0.label.contains("Alice Ready") } && $0.contains { $0.label.hasSuffix(previewLabel) }
        }
        let settledPreview = try XCTUnwrap(settled.first { $0.label.hasSuffix(previewLabel) })
        XCTAssertEqual(settledPreview.object.accessibilityFrame.height, previewHeight, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(memo.height(for: heightKey)), previewHeight, accuracy: 0.5)
        let settledHeight = host.sizeThatFits(in: CGSize(width: 370, height: 1000)).height
        print("Synthetic invite first labels: \(labels); settled labels: \(settled.map(\.label))")
        print("Synthetic invite row heights: first=\(firstHeight), settled=\(settledHeight)")
        XCTAssertEqual(firstHeight, settledHeight, accuracy: 0.5)
        XCTAssertTrue(settled.contains { $0.label.contains("Please join the synthetic planning session") })
        XCTAssertFalse(settled.contains { $0.label.contains("invite.ics") })
        XCTAssertFalse(settled.contains { exposesInviteSubject($0.label, subject: subject, previewLabel: previewLabel) })
        XCTAssertEqual(fixture.api.getAttachmentCallCountSnapshot(), 0)
        XCTAssertEqual(attachment.state, .queued)
        print("Synthetic invite ICS requests while held and settled: 0")
    }

    func testLongInviteRow_warmedAnalysisUnresolved_noICSNoSubjectNoDownload() async throws {
        let subject = "Invitation: Synthetic planning"
        let message = fixture.message(id: "long-invite-hold", subject: subject, body: "Invitation from Google Calendar\n" +
            (0..<1000).map { "Synthetic line \($0)" }.joined(separator: "\n") +
            "\nWhen\nFriday Apr 24, 2026 • 5:30pm – 6:30pm")
        XCTAssertTrue(CalendarInvitePreviewBuilder().canBuildPreview(
            canonicalHTML: "", bodyText: message.bodyText, subject: subject))
        message.bodyStorageURI = "synthetic-unavailable-html"
        let attachment = AttachmentBuilder().withId("invite-ics-\(UUID().uuidString)")
            .withFilename("invite.ics").withMimeType("text/calendar").withByteSize(2048)
            .queued().forMessage(message).build(in: fixture.context)
        message.hasAttachments = true
        try fixture.context.save()
        let analysis = MessageBubbleHTMLAnalysis(hasHTMLSource: true, referencedInlineContentIDs: [],
            nonDisplayableInlineContentIDs: [], supportsCalendarInvitePreviewCard: true)
        let result = MessageBubbleContentResult(fullTextContent: nil, hasRichHTMLContent: false,
            sharedDocumentLinks: [], forwardedDisplayContent: nil, htmlAnalysis: analysis)
        let loader = GatedMessageBubbleLoader(
            senderResults: [MessageBubbleSenderResult(name: "Alice Ready", avatarURL: nil, imageData: nil)],
            contentResults: [result], gatedSenderCallIndex: 1, gatedContentCallIndex: nil)
        await VirtualScrollState.warmRowMemos([message.objectID], in: fixture.stack.newBackgroundContext())
        let row = ChatMessageRowModelMapper.map(message)
        XCTAssertTrue(row.storedTextBuildsInviteCard)
        let host = try mountProbe(row, loader: loader)
        let entered = await loader.waitForSenderGateEntry()
        XCTAssertTrue(entered)
        let first = await hostedAccessibilityElements(in: host.view) { !$0.isEmpty }
        let labels = first.map(\.label)
        XCTAssertFalse(labels.contains { $0.contains("invite.ics") }, "\(labels)")
        let previewLabel = "Email preview: \(subject)"
        XCTAssertFalse(labels.contains { exposesInviteSubject($0, subject: subject, previewLabel: previewLabel) }, "\(labels)")
        XCTAssertFalse(labels.isEmpty)
        XCTAssertEqual(fixture.api.getAttachmentCallCountSnapshot(), 0)
        XCTAssertEqual(attachment.state, .queued)
        let contentLoaded = await waitForContentLoad(loader)
        XCTAssertTrue(contentLoaded)
        XCTAssertEqual(fixture.api.getAttachmentCallCountSnapshot(), 0)
        XCTAssertEqual(attachment.state, .queued)
        await loader.release()
        let settled = await hostedAccessibilityElements(in: host.view) { $0.contains { $0.label.contains("Alice Ready") } }
        print("Synthetic invite first labels: \(labels); settled labels: \(settled.map(\.label))")
        XCTAssertFalse(settled.isEmpty)
        XCTAssertFalse(settled.contains { $0.label.contains("invite.ics") })
        XCTAssertFalse(settled.contains { exposesInviteSubject($0.label, subject: subject, previewLabel: previewLabel) })
        XCTAssertEqual(fixture.api.getAttachmentCallCountSnapshot(), 0)
        XCTAssertEqual(attachment.state, .queued)
        print("Synthetic invite ICS requests while held and settled: 0")
    }

    private func exposesInviteSubject(_ label: String, subject: String, previewLabel: String) -> Bool {
        let rowLabel = label.hasSuffix(previewLabel) ? String(label.dropLast(previewLabel.count)) : label
        return rowLabel.contains(subject)
    }

    /// Waits 20 s, not 5: the renderer gives one attempt 5 s (`startTimeout`) and the preview then
    /// tries once more after a second, so a 5 s wait left no room for a slow render and failed on
    /// CI (2026-12-22) with nothing wrong. It returns as soon as the snapshot is recorded.
    private func waitForSnapshot(messageID: String) async -> RenderedMessageSnapshotMetadata? {
        let deadline = Date().addingTimeInterval(20)
        repeat {
            if let snapshot = await RenderedMessageCache.shared.snapshotMetadataNewestFirst(messageId: messageID).first {
                return snapshot
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        } while Date() < deadline
        return nil
    }

    private func waitForContentLoad(_ loader: GatedMessageBubbleLoader) async -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while await loader.contentCallCount() == 0 {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    private func mountProbe(
        _ row: ChatMessageRowModel, loader: any MessageBubbleLoading, isOneToOne: Bool = true
    ) throws -> UIHostingController<some View> {
        let host = try mountInTestWindow(probe(row, loader: loader, isOneToOne: isOneToOne))
        addTeardownBlock { @MainActor in host.view.window?.rootViewController = nil }
        return host
    }

    private func probe(_ row: ChatMessageRowModel, loader: any MessageBubbleLoading, isOneToOne: Bool) -> some View {
        MessageBubble(message: row, messageBubbleLoader: loader,
            fullEmailOpener: InertRowFullEmailOpener(), originalEmailSourceWarmer: InertRowSourceWarmer(),
            prefetchedSenderName: row.prefetchedSenderName,
            isEffectivelyOneToOneConversation: isOneToOne, transcriptWidth: 370,
            onOpenFullMessage: { _, _ in }, onSendRecoveryAction: { _ in }, onSentReplyEchoContentPublished: {})
            .frame(width: 370)
            .environment(\.managedObjectContext, fixture.context)
            .environmentObject(fixture.dependencies)
            .environment(\.openURL, OpenURLAction { _ in .handled })
    }

    /// What a cell's spinner says while its image downloads: the system's label for an
    /// indeterminate `ProgressView`.
    private static let downloadingLabel = "In progress"

    // MARK: - Mounting

    @MainActor
    private struct MountedRow {
        let elements: [HostedAccessibilityElement]
        let events: Events
        /// Each element with its ancestors and their actions, so a failure on an OS this suite
        /// was not written on says where a label or an action went (CI's iOS 26 gave PR 553's
        /// conversation rows no actions where iOS 27.0 did).
        var dump: String { elements.map(\.descriptionWithAncestry).joined(separator: "\n") }
    }

    @MainActor
    final class Events {
        var opened: [EmailReaderOpenSource] = []
    }

    private func mount(
        _ message: Message,
        senderName: String? = nil,
        content: MessageBubbleContentResult? = nil,
        style: MessageBubbleStyle = .standard,
        isNewest: Bool = false,
        waitsForTheSpeaker: Bool = true,
        until extra: @escaping ([HostedAccessibilityElement]) -> Bool = { _ in true }
    ) async throws -> MountedRow {
        let events = Events()
        let row = ChatMessageRowModelMapper.map(message)
        let loader = MockMessageBubbleLoader(
            senderResults: senderName.map { [MessageBubbleSenderResult(name: $0, avatarURL: nil, imageData: nil)] } ?? [],
            contentResults: content.map { [$0] } ?? []
        )
        let bubble = MessageBubble(
            message: row,
            messageBubbleLoader: loader,
            fullEmailOpener: InertRowFullEmailOpener(),
            originalEmailSourceWarmer: InertRowSourceWarmer(),
            isEffectivelyOneToOneConversation: true,
            transcriptWidth: 370,
            isNewestInTranscript: isNewest,
            style: style,
            onOpenFullMessage: { _, source in events.opened.append(source) },
            onSendRecoveryAction: { _ in },
            onSentReplyEchoContentPublished: {}
        )
        let host = try mountInTestWindow(
            VStack(spacing: 0) {
                bubble
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button("Reply") {}
                        Button("Copy") {}
                    }
                Spacer(minLength: 0)
            }
            .frame(width: 402, height: 700)
            .environment(\.managedObjectContext, fixture.context)
            .environmentObject(fixture.dependencies)
            .environment(\.openURL, OpenURLAction { _ in .handled })
        )
        addTeardownBlock { @MainActor in
            host.view.window?.rootViewController = nil
        }
        let expectedName = message.isFromMe ? "You" : (senderName ?? "")
        let elements = await hostedAccessibilityElements(in: host.view, timeout: 5) { elements in
            (!waitsForTheSpeaker || elements.contains { $0.label.hasPrefix(expectedName) }) && extra(elements)
        }
        return MountedRow(elements: elements, events: events)
    }

    // MARK: - Fixture

    @MainActor
    private final class Fixture {
        let stack: TestCoreDataStack
        let dependencies: Dependencies
        let htmlContentHandler: HTMLContentHandler
        let api = MockGmailAPIClient()
        var context: NSManagedObjectContext { dependencies.viewContext }
        private let idSuffix = UUID().uuidString
        private let start = Date(timeIntervalSince1970: 1_800_000_000)

        /// `downloaderSeesTheStore` false gives the attachments' downloader an empty store of its
        /// own, which cannot find this suite's attachments, so a queued one stays queued.
        init(test: XCTestCase, downloaderSeesTheStore: Bool = true) throws {
            stack = TestCoreDataStack()
            let messagesDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("MessageRowAccessibilityHostedTests-\(UUID().uuidString)", isDirectory: true)
            test.addTeardownBlock {
                try? FileManager.default.removeItem(at: messagesDirectory)
            }
            htmlContentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
            let coreDataStack = CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
            let tokenManager = MockTokenManager()
            dependencies = Dependencies(
                coreDataStack: coreDataStack,
                authSession: AuthSession(
                    tokenManagerProvider: { MockTokenManager() },
                    keychainService: MockKeychainService(),
                    userDefaults: UserDefaults(suiteName: "MessageRowAccessibilityHostedTests.\(UUID().uuidString)")!,
                    clearConversationCaches: {},
                    cleanupDownloads: {},
                    resetCoreDataStore: {},
                    clearAttachmentCache: {}
                ),
                tokenManager: tokenManager,
                gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
                contactsResolver: NobodyContactsResolver(),
                htmlContentHandler: htmlContentHandler,
                attachmentDownloader: AttachmentDownloader(
                    apiClient: api,
                    coreDataStack: downloaderSeesTheStore
                        ? coreDataStack
                        : CoreDataStack(persistentContainerForTesting: TestCoreDataStack().persistentContainer)
                )
            )
        }

        /// An inline (`cid:`) image still queued, of unknown size: collapsed until it downloads
        /// (`InlineImagePresentationPolicy`), so the grid draws nothing for it.
        func attachCollapsedInlineImage(to message: Message) {
            _ = AttachmentBuilder()
                .withId("row-a11y-inline-\(idSuffix)")
                .withFilename("inline.png")
                .withMimeType("image/png")
                .withContentId("inline-\(idSuffix)")
                // A photo's size: the builder's 1 KB default reads as a signature image, which
                // the display filter drops before the grid is asked.
                .withByteSize(400_000)
                .queued()
                .forMessage(message)
                .build(in: context)
            message.hasAttachments = true
            try? context.save()
        }

        func message(id: String, subject: String, body: String, fromMe: Bool = false) -> Message {
            var builder = MessageBuilder()
                .withId("row-a11y-\(id)-\(idSuffix)")
                .withSubject(subject)
                .withBody(body)
                .withSnippet(body)
                .withDate(start)
                .withSender(email: fromMe ? "me@example.com" : "alice@example.com", name: fromMe ? "Me" : "Alice Header")
                .read()
            if fromMe {
                builder = builder.fromMe()
            }
            let message = builder.build(in: context)
            try? context.save()
            return message
        }

        func attach(to message: Message, filename: String, failed: Bool) {
            var builder = AttachmentBuilder()
                .withId("row-a11y-att-\(filename)-\(idSuffix)")
                .asImage()
                .withFilename(filename)
                .withByteSize(50_000)
                .forMessage(message)
            builder = failed ? builder.failed() : builder.downloaded()
            _ = builder.build(in: context)
            message.hasAttachments = true
            try? context.save()
        }

        func time(_ message: Message) -> String {
            TimestampFormatter.format(message.internalDate)
        }
    }
}

/// A reader opener that opens nothing: the rows record what their activation asked for.
@MainActor
private final class InertRowFullEmailOpener: FullEmailOpening {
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

private struct InertRowSourceWarmer: OriginalEmailSourceWarming {
    func warmOriginalEmailSource(request: OriginalEmailWarmRequest) async {}
}
#endif
