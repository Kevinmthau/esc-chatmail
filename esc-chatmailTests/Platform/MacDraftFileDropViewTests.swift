#if os(macOS)
import AppKit
import CoreData
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import XCTest
@testable import esc_chatmail

/// A file dropped on the Mac's chat (`View.macDraftFileDrop`, `MacDraftFileDropView`), and the
/// two views in front of the chat that hand a file drag to it instead of taking it themselves
/// (`MacFileDropForwarder`): the reply field's text view and an email's web view. Mac only, so
/// it runs in `Mac.xctestplan`.
///
/// HONEST SCOPE: the views are mounted in a window that is never shown, and each is handed a
/// drag directly (`FakeDraggingInfo`), which is what AppKit does once it has chosen a view. No
/// file is dragged and no test asks AppKit which view it would choose: that was measured once,
/// through AppKit's private hit test, and is written down in `docs/mac-app-plan.md` ("Files").
/// So these pin what each view does with a drag it is given, not that it is given it, and
/// nothing here has been seen in the app. No sheet is presented either: AppKit attaches a real
/// one only to a window on screen, so "the chat's window has a sheet attached" is a window
/// that answers so (`SheetStubWindow`). That pins that the drop view asks its window about a
/// sheet, for a drag and for a paste; whether AppKit offers a drag, or sends Command-V, to a
/// window under a real sheet was not measured.
@MainActor
final class MacDraftFileDropViewTests: XCTestCase {
    // MARK: - The drop view

    /// Revert-check: returning false from `MacDraftFileDropView.performDragOperation` without
    /// calling `onDropFiles` makes this fail; returning `[]` from `operation(for:)` makes the
    /// first assertion fail.
    func testFileDrag_overTheChat_isACopy_andTheDropHandsOverTheFilesInOrder() throws {
        let harness = try Harness(window: try makeTestHostWindow())
        let files = [URL(fileURLWithPath: "/tmp/One.pdf"), URL(fileURLWithPath: "/tmp/Two.png")]
        let drag = FakeDraggingInfo.files(files, in: harness.window)

        XCTAssertEqual(harness.dropView.draggingEntered(drag), .copy)
        XCTAssertEqual(harness.dropView.draggingUpdated(drag), .copy)
        XCTAssertTrue(harness.dropView.prepareForDragOperation(drag))
        XCTAssertTrue(harness.dropView.performDragOperation(drag))

        XCTAssertEqual(harness.model.drops.map { $0.map(\.path) }, [["/tmp/One.pdf", "/tmp/Two.png"]])
        harness.close()
    }

    /// The drop reports what the chat answered, so a drop the composer refuses slides back.
    ///
    /// Revert-check: returning true from `performDragOperation` whatever `onDropFiles`
    /// answers makes this fail.
    func testDrop_theChatRefuses_isNotTaken() throws {
        let harness = try Harness(window: try makeTestHostWindow())
        harness.model.takesDrops = false
        let drag = FakeDraggingInfo.files([URL(fileURLWithPath: "/tmp/One.pdf")], in: harness.window)

        XCTAssertFalse(harness.dropView.performDragOperation(drag))
        XCTAssertEqual(harness.model.drops.count, 1)
        harness.close()
    }

    /// Revert-check: passing `acceptsFiles: true` in `operation(for:)` whatever the closure
    /// answers makes every assertion fail; dropping the `operation(for:)` guard from
    /// `performDragOperation` makes the last two fail.
    func testFileDrag_whileTheReplyCannotTakeFiles_isRefused_beforeAndAtTheDrop() throws {
        let harness = try Harness(window: try makeTestHostWindow())
        harness.model.accepts = false
        let drag = FakeDraggingInfo.files([URL(fileURLWithPath: "/tmp/One.pdf")], in: harness.window)

        XCTAssertEqual(harness.dropView.draggingEntered(drag), [])
        XCTAssertEqual(harness.dropView.draggingUpdated(drag), [])
        XCTAssertFalse(harness.dropView.prepareForDragOperation(drag))
        XCTAssertFalse(harness.dropView.performDragOperation(drag))
        XCTAssertTrue(harness.model.drops.isEmpty)
        harness.close()
    }

    /// A send or an import can start between the drag coming in and the drop.
    func testDrop_afterTheReplyStoppedTakingFiles_isRefused() throws {
        let harness = try Harness(window: try makeTestHostWindow())
        let drag = FakeDraggingInfo.files([URL(fileURLWithPath: "/tmp/One.pdf")], in: harness.window)
        XCTAssertEqual(harness.dropView.draggingEntered(drag), .copy)

        harness.model.accepts = false

        XCTAssertFalse(harness.dropView.performDragOperation(drag))
        XCTAssertTrue(harness.model.drops.isEmpty)
        harness.close()
    }

    /// Revert-check: passing `carriesFiles: true` in `operation(for:)` whatever the
    /// pasteboard holds makes the text drag fail; reading every URL (`options: [:]`) in
    /// `carriesFiles` makes the link fail.
    func testDrag_ofTextOrALink_isNotTheChats() throws {
        let harness = try Harness(window: try makeTestHostWindow())
        let text = FakeDraggingInfo.text("Some words", in: harness.window)
        let link = FakeDraggingInfo(
            pasteboard: FakeDraggingInfo.pasteboard(
                holding: [try XCTUnwrap(NSURL(string: "https://example.com/a.pdf"))]
            ),
            window: harness.window
        )

        XCTAssertEqual(harness.dropView.draggingEntered(text), [])
        XCTAssertFalse(harness.dropView.performDragOperation(text))
        XCTAssertEqual(harness.dropView.draggingEntered(link), [])
        XCTAssertFalse(harness.dropView.performDragOperation(link))
        XCTAssertTrue(harness.model.drops.isEmpty)
        harness.close()
    }

    /// Revert-check: passing `sourceAllowsCopy: true` in `operation(for:)` whatever the
    /// source allows makes this fail.
    func testFileDrag_whoseSourceAllowsNoCopy_isRefused() throws {
        let harness = try Harness(window: try makeTestHostWindow())
        let drag = FakeDraggingInfo.files(
            [URL(fileURLWithPath: "/tmp/One.pdf")],
            in: harness.window,
            sourceOperationMask: [.link]
        )

        XCTAssertEqual(harness.dropView.draggingEntered(drag), [])
        harness.close()
    }

    /// AppKit asks about a drag at every move of the pointer, and what a drag carries is a
    /// question to the pasteboard server. It is asked once for each drag.
    ///
    /// The pasteboard is emptied after the drag came in, which no real drag's is: it is how
    /// a second question would show, by being answered differently.
    ///
    /// Revert-check: passing `Self.carriesFiles(sender.draggingPasteboard)` in place of
    /// `carriesFiles(sender)` in `MacDraftFileDropView.operation(for:)` makes the update's
    /// assertion fail. Returning the kept answer whatever the drag's sequence number makes
    /// the last assertion fail.
    func testFileDrag_isAskedOfThePasteboardOnce_andTheNextDragIsAskedAgain() throws {
        let harness = try Harness(window: try makeTestHostWindow())
        let pasteboard = FakeDraggingInfo.pasteboard(holding: [URL(fileURLWithPath: "/tmp/One.pdf") as NSURL])
        let drag = FakeDraggingInfo(pasteboard: pasteboard, window: harness.window)
        XCTAssertEqual(harness.dropView.draggingEntered(drag), .copy)

        pasteboard.clearContents()
        XCTAssertFalse(MacDraftFileDropView.carriesFiles(pasteboard))

        XCTAssertEqual(harness.dropView.draggingUpdated(drag), .copy)
        // The drop reads the files themselves, whatever was kept, and finds none.
        XCTAssertFalse(harness.dropView.performDragOperation(drag))
        XCTAssertTrue(harness.model.drops.isEmpty)

        let text = FakeDraggingInfo.text("Some words", in: harness.window)
        XCTAssertNotEqual(text.draggingSequenceNumber, drag.draggingSequenceNumber)
        XCTAssertEqual(harness.dropView.draggingEntered(text), [])
        harness.close()
    }

    /// The chat is behind the sheet then, and an alert about the drop would wait unseen
    /// behind it too.
    ///
    /// Revert-check: passing `takesPaste: acceptsFiles()` in
    /// `MacDraftFileDropView.operation(for:)`, in place of the drop view's `takesPaste`,
    /// makes this fail: the drag is a copy and the drop is taken with the sheet up.
    func testFileDrag_whileTheChatsWindowHasASheet_isRefused_andTakenOnceTheSheetIsGone() throws {
        let window = SheetStubWindow.make(identifier: nil, hasSheet: true)
        let harness = try Harness(window: window)
        defer { harness.close() }
        let drag = FakeDraggingInfo.files([URL(fileURLWithPath: "/tmp/One.pdf")], in: harness.window)

        XCTAssertEqual(harness.dropView.draggingEntered(drag), [])
        XCTAssertFalse(harness.dropView.prepareForDragOperation(drag))
        XCTAssertFalse(harness.dropView.performDragOperation(drag))
        XCTAssertTrue(harness.model.drops.isEmpty)

        // The premise: nothing but the sheet was in the way.
        window.stubbedSheet = nil
        XCTAssertEqual(harness.dropView.draggingUpdated(drag), .copy)
        XCTAssertTrue(harness.dropView.performDragOperation(drag))
        XCTAssertEqual(harness.model.drops.count, 1)
    }

    /// The drop view is behind the whole chat and must take no click from it.
    ///
    /// Revert-check: deleting the `hitTest(_:)` override from `MacDraftFileDropView` makes
    /// this fail.
    func testDropView_takesNoClicks() throws {
        let harness = try Harness(window: try makeTestHostWindow())
        let inside = NSPoint(x: harness.dropView.bounds.midX, y: harness.dropView.bounds.midY)
        XCTAssertTrue(harness.dropView.bounds.contains(inside))

        XCTAssertNil(harness.dropView.hitTest(harness.dropView.convert(inside, to: harness.dropView.superview)))
        harness.close()
    }

    /// Revert-check: deleting `registerForDraggedTypes([.fileURL])` from the initializer
    /// makes this fail. Unregistered, AppKit never offers the view a drag at all.
    func testDropView_isRegisteredForFiles_andFillsTheChat() throws {
        let harness = try Harness(window: try makeTestHostWindow())

        XCTAssertEqual(harness.dropView.registeredDraggedTypes, [.fileURL])
        XCTAssertEqual(harness.dropView.convert(harness.dropView.bounds, to: nil).size, Harness.size)
        harness.close()
    }

    /// Nothing in the app decodes this view, but `init(coder:)` is a required initializer and
    /// must not be a trap in the release build: a decoded view is a drop view like any other.
    ///
    /// HONEST SCOPE: not revert-checked. Putting the `fatalError` back does not fail this
    /// test, it stops the test host. Whether an archive carries the view's registered types
    /// by itself was not measured, so the `registerForDraggedTypes` call in `init(coder:)` is
    /// not pinned by this either.
    func testDropView_decodedFromAnArchive_isRegisteredForFiles_andTakesNoClicks() throws {
        let archive = try NSKeyedArchiver.archivedData(
            withRootObject: MacDraftFileDropView(frame: NSRect(x: 0, y: 0, width: 40, height: 40)),
            requiringSecureCoding: false
        )
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archive)
        unarchiver.requiresSecureCoding = false
        let decoded = try XCTUnwrap(
            unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? MacDraftFileDropView
        )

        XCTAssertTrue(decoded.registeredDraggedTypes.contains(.fileURL))
        XCTAssertNil(decoded.hitTest(NSPoint(x: 20, y: 20)))
    }

    // MARK: - Found by the views in front of it

    /// Revert-check: returning the drop view from `dropView(under:at:)` whether or not its
    /// frame holds the point makes the second assertion fail; returning nil for it always
    /// makes the first fail.
    func testDropViewLookup_findsTheChatUnderAPoint_andNothingOutsideIt() throws {
        let harness = try Harness(window: try makeTestHostWindow(), chatSize: CGSize(width: 200, height: 150))
        let frame = harness.dropView.convert(harness.dropView.bounds, to: nil)

        XCTAssertTrue(
            MacDraftFileDropView.dropView(in: harness.window, at: NSPoint(x: frame.midX, y: frame.midY))
                === harness.dropView
        )
        XCTAssertNil(
            MacDraftFileDropView.dropView(in: harness.window, at: NSPoint(x: frame.maxX + 20, y: frame.midY))
        )
        XCTAssertNil(MacDraftFileDropView.dropView(in: nil, at: .zero))
        harness.close()
    }

    // MARK: - The reply field

    /// A text view given a file types its path at the pointer. In a reply the file is
    /// attached instead, and the draft is left as it was.
    ///
    /// Revert-check: deleting the `draggingEntered`, `prepareForDragOperation` and
    /// `performDragOperation` overrides from `MacReplyTextView` makes this fail: the drop is
    /// not handed over and "/tmp/One.pdf" is typed into the draft.
    func testFileDrag_onTheReplyField_goesToTheChat_andTypesNothing() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        let textView = try harness.replyTextView()
        let drag = FakeDraggingInfo.files(
            [URL(fileURLWithPath: "/tmp/One.pdf")],
            in: harness.window,
            at: textView.convert(NSPoint(x: 5, y: 5), to: nil)
        )

        XCTAssertEqual(textView.draggingEntered(drag), .copy)
        XCTAssertEqual(textView.draggingUpdated(drag), .copy)
        XCTAssertTrue(textView.prepareForDragOperation(drag))
        XCTAssertTrue(textView.performDragOperation(drag))
        textView.concludeDragOperation(drag)

        XCTAssertEqual(harness.model.drops.map { $0.map(\.path) }, [["/tmp/One.pdf"]])
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(harness.model.text, "Hello")
        harness.close()
    }

    /// Revert-check: answering `nil` from `MacFileDropForwarder.draggingEntered` where it
    /// finds no drop view (so the text view takes the drag) makes this fail.
    func testFileDrag_onAReplyFieldWithNoChatBehindIt_isRefused_andTypesNothing() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello", hasDropView: false)
        let textView = try harness.replyTextView()
        let drag = FakeDraggingInfo.files(
            [URL(fileURLWithPath: "/tmp/One.pdf")],
            in: harness.window,
            at: textView.convert(NSPoint(x: 5, y: 5), to: nil)
        )

        XCTAssertEqual(textView.draggingEntered(drag), [])
        XCTAssertFalse(textView.prepareForDragOperation(drag))
        XCTAssertFalse(textView.performDragOperation(drag))
        textView.concludeDragOperation(drag)

        XCTAssertEqual(textView.string, "Hello")
        harness.close()
    }

    /// Revert-check: refusing where the forwarder answers nil (`?? []` in place of
    /// `?? super.draggingEntered(sender)`, and the same in `performDragOperation`) makes
    /// this fail.
    func testTextDrag_onTheReplyField_isStillTheTextViews() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "")
        let textView = try harness.replyTextView()
        let drag = FakeDraggingInfo.text(
            "Dragged words",
            in: harness.window,
            at: textView.convert(NSPoint(x: 5, y: 5), to: nil)
        )

        XCTAssertNotEqual(textView.draggingEntered(drag), [])
        XCTAssertTrue(textView.prepareForDragOperation(drag))
        XCTAssertTrue(textView.performDragOperation(drag))
        textView.concludeDragOperation(drag)

        XCTAssertEqual(textView.string, "Dragged words")
        XCTAssertTrue(harness.model.drops.isEmpty)
        harness.close()
    }

    /// A drag that left is forgotten: the next drag, of text, is the text view's again.
    ///
    /// Revert-check: deleting `end()` from `MacFileDropForwarder.draggingExited` makes this
    /// fail: the text drag's update is answered as the file drag was.
    func testFileDrag_thatLeavesTheField_isForgotten() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "")
        let textView = try harness.replyTextView()
        let at = textView.convert(NSPoint(x: 5, y: 5), to: nil)
        harness.model.accepts = false
        let files = FakeDraggingInfo.files([URL(fileURLWithPath: "/tmp/One.pdf")], in: harness.window, at: at)
        XCTAssertEqual(textView.draggingEntered(files), [])

        textView.draggingExited(files)

        let text = FakeDraggingInfo.text("Dragged words", in: harness.window, at: at)
        XCTAssertNotEqual(textView.draggingUpdated(text), [])
        harness.close()
    }

    // MARK: - An email's web view

    /// Revert-check: deleting the `draggingEntered` and `performDragOperation` overrides from
    /// `LayoutAwareWKWebView` makes this fail: WebKit takes the drop and nothing reaches the
    /// chat.
    func testFileDrag_onAnEmailCard_goesToTheChat() throws {
        let harness = try Harness(window: try makeTestHostWindow(), hasWebView: true)
        let webView = try harness.webView()
        let drag = FakeDraggingInfo.files(
            [URL(fileURLWithPath: "/tmp/One.pdf")],
            in: harness.window,
            at: webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
        )

        XCTAssertEqual(webView.draggingEntered(drag), .copy)
        XCTAssertEqual(webView.draggingUpdated(drag), .copy)
        XCTAssertTrue(webView.prepareForDragOperation(drag))
        XCTAssertTrue(webView.performDragOperation(drag))
        webView.concludeDragOperation(drag)

        XCTAssertEqual(harness.model.drops.map { $0.map(\.path) }, [["/tmp/One.pdf"]])
        harness.close()
    }

    /// The reader's sheet has no chat behind it. A `WKWebView` given the file would load it in
    /// place of the email.
    ///
    /// Revert-check: deleting the drag overrides from `LayoutAwareWKWebView` makes this fail:
    /// WebKit answers the drag with a copy and takes the drop.
    func testFileDrag_onAWebViewWithNoChatBehindIt_isRefused() throws {
        let harness = try Harness(window: try makeTestHostWindow(), hasDropView: false, hasWebView: true)
        let webView = try harness.webView()
        let drag = FakeDraggingInfo.files(
            [URL(fileURLWithPath: "/tmp/One.pdf")],
            in: harness.window,
            at: webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
        )

        XCTAssertEqual(webView.draggingEntered(drag), [])
        XCTAssertEqual(webView.draggingUpdated(drag), [])
        XCTAssertFalse(webView.prepareForDragOperation(drag))
        XCTAssertFalse(webView.performDragOperation(drag))
        webView.concludeDragOperation(drag)
        harness.close()
    }

    /// No drag reaches WebKit, with a chat behind the web view or without one.
    ///
    /// Revert-check: answering with `super`'s where the forwarder answers nil (as
    /// `MacReplyTextView` does) makes this fail.
    func testTextOrLinkDrag_onAWebView_isRefused() throws {
        let harness = try Harness(window: try makeTestHostWindow(), hasWebView: true)
        let webView = try harness.webView()
        let at = webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
        let link = FakeDraggingInfo(
            pasteboard: FakeDraggingInfo.pasteboard(
                holding: [try XCTUnwrap(NSURL(string: "https://example.com/"))]
            ),
            window: harness.window,
            locationInWindow: at
        )

        XCTAssertEqual(webView.draggingEntered(link), [])
        XCTAssertFalse(webView.prepareForDragOperation(link))
        XCTAssertFalse(webView.performDragOperation(link))
        webView.concludeDragOperation(link)
        XCTAssertTrue(harness.model.drops.isEmpty)
        harness.close()
    }

    // MARK: - Pasted into the reply field

    /// A pasteboard of the test's own for a paste, never the one the user copies to. The
    /// test releases it: it lives in the pasteboard server.
    ///
    /// - Parameters:
    ///   - address: A URL the pasteboard carries as `public.url`, as a string.
    ///   - richText: RTFD the pasteboard carries (`TestRichTextData`).
    private func pasteboard(
        files: [URL] = [],
        text: String? = nil,
        image: (type: NSPasteboard.PasteboardType, data: Data)? = nil,
        address: String? = nil,
        richText: Data? = nil
    ) -> NSPasteboard {
        var objects: [NSPasteboardWriting] = files.map { $0 as NSURL }
        if let text { objects.append(text as NSString) }
        let pasteboard = FakeDraggingInfo.pasteboard(holding: objects)
        if let image {
            pasteboard.addTypes([image.type], owner: nil)
            pasteboard.setData(image.data, forType: image.type)
        }
        if let address {
            pasteboard.addTypes([.URL], owner: nil)
            pasteboard.setString(address, forType: .URL)
        }
        if let richText {
            pasteboard.addTypes([.rtfd], owner: nil)
            pasteboard.setData(richText, forType: .rtfd)
        }
        return pasteboard
    }

    /// The address of a picture on a web page, for a pasteboard that carries a picture
    /// with its address as its text.
    private static let pictureAddress = "https://example.com/pictures/cat.png"

    private func makePasteDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacDraftFileDropViewTests-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])

    /// A text view pastes a copied file as its path. In a reply the file is attached, as one
    /// dropped on the chat is, and the draft is left as it was.
    ///
    /// Revert-check: not handing the files to the chat in the `.attachFiles` case of
    /// `MacReplyTextView.answerPaste` makes this fail. HONEST SCOPE: the test calls
    /// `answerPaste`, never the paste command, which reads what the user has copied;
    /// that the command asks `answerPaste` first is `ReplyFieldPasteSourceTests`' to pin.
    func testPaste_ofCopiedFiles_attachesThem_andTypesNothing() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = [URL(fileURLWithPath: "/tmp/One.pdf"), URL(fileURLWithPath: "/tmp/Two.png")]
        // A file copied in the Finder carries its name as text too.
        let copied = pasteboard(files: files, text: "One.pdf")
        defer { copied.releaseGlobally() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertEqual(harness.model.drops, [files])
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 0)
        harness.close()
    }

    /// While a send owns the draft, or an import is running, the reply takes no file. The
    /// paste is refused with a beep and is still not the text view's: it would type the path.
    ///
    /// Revert-check: returning false from `MacReplyTextView.answerPaste` where the chat
    /// refuses the files makes this fail.
    func testPaste_ofCopiedFiles_theChatCannotTake_isRefused_andStillTypesNothing() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        harness.model.accepts = false
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(files: [URL(fileURLWithPath: "/tmp/One.pdf")])
        defer { copied.releaseGlobally() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertTrue(harness.model.drops.isEmpty)
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 1)
        harness.close()
    }

    /// Revert-check: answering `nil != true` as taken (dropping the `!= true` from the
    /// `.attachFiles` case) makes this fail: with no chat behind the field the paste would
    /// do nothing and say nothing.
    func testPaste_ofCopiedFiles_withNoChatBehindTheField_isRefused() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello", hasDropView: false)
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(files: [URL(fileURLWithPath: "/tmp/One.pdf")])
        defer { copied.releaseGlobally() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 1)
        harness.close()
    }

    /// Words are the text view's to paste, with a picture beside them or not: cells copied
    /// from a spreadsheet carry both.
    ///
    /// Revert-check: asking about the image before the text in
    /// `ReplyFieldPastePolicy.action` makes the second assertion fail.
    func testPaste_ofText_isLeftToTheTextView() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let refusals = PasteRefusals()
        let words = pasteboard(text: "Some words")
        let wordsAndPicture = pasteboard(text: "A1\tB1", image: (.png, Self.pngBytes))
        defer {
            words.releaseGlobally()
            wordsAndPicture.releaseGlobally()
        }

        let textView = try harness.replyTextView(pastingFrom: words, imageDirectory: directory, refusals: refusals)
        XCTAssertFalse(textView.answerPaste())
        textView.pasteboardForPaste = { wordsAndPicture }
        XCTAssertFalse(textView.answerPaste())

        XCTAssertTrue(harness.model.drops.isEmpty)
        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertEqual(refusals.count, 0)
        harness.close()
    }

    /// A picture copied with its own address as the pasteboard's text and its URL alike.
    /// The picture is what was copied: it is attached, and the address is not typed.
    ///
    /// HONEST SCOPE: no app is known to write this pasteboard. It was thought to be what
    /// Copy Image in a web view writes, on a reading of WebKit's source that was wrong: what
    /// that writes was measured and is the next test's
    /// (`testPaste_ofAPictureCopiedInAWebView_attachesThePagesOwnFile`).
    ///
    /// Revert-check: passing `textIsOnlyTheCopiedAddress: false` in
    /// `MacReplyTextView.pasteAction` makes this fail: the paste is left to the text view.
    func testPaste_ofAnImageCopiedWithItsAddress_attachesTheImage_andTypesNothing() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(text: Self.pictureAddress, image: (.tiff, tiff), address: Self.pictureAddress)
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())
        await textView.pastedPictureTask?.value

        let file = try XCTUnwrap(harness.model.pastedImageFiles.first)
        XCTAssertEqual(file.lastPathComponent, "Pasted Image.png")
        XCTAssertEqual(harness.model.pastedImageFiles.count, 1)
        XCTAssertTrue(harness.model.drops.isEmpty)
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 0)
    }

    /// A picture with its address is an attachment like any other once it is decided to be
    /// one: where the chat cannot take it now, the paste beeps and nothing is typed in its
    /// place. The same paste a moment later is taken, and an address typed meanwhile would
    /// be in the draft for good.
    ///
    /// Revert-check: answering false from `MacReplyTextView.answerPaste` where the pictures
    /// were refused (handing the paste to the text view) makes the first assertion fail.
    func testPaste_ofAPictureWithItsAddress_theChatCannotTake_isRefused_andTypesNothing() throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(text: Self.pictureAddress, image: (.tiff, tiff), address: Self.pictureAddress)
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        harness.model.accepts = false
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    // MARK: - A picture copied in a web view

    /// What Copy Image in a web view leaves on the pasteboard, as measured 2026-11-14 on
    /// macOS 27.2.1 in a `WKWebView` whose general pasteboard was one of the probe's own: a
    /// TIFF, rich text that holds the file the page served and nothing else, and no text.
    /// The file is what is attached, as the page served it, and the TIFF is never read: it
    /// was 27 MB for a JPEG of 0.74 MB, and written again it was a PNG of 6 MB.
    ///
    /// HONEST SCOPE: the pasteboard is the test's own, filled as the measurement found one.
    /// The web archive and the HTML it also had are left out: the field asks for neither.
    /// Safari's own pasteboard has not been looked at, and nothing was pasted in the app.
    ///
    /// Revert-check: dropping the `MacPastedRichText.solePicturePreparation` step from
    /// `MacReplyTextView.image(on:)` makes the name, the bytes and the last `provided`
    /// assertion fail: the TIFF is read and written again.
    func testPaste_ofAPictureCopiedInAWebView_attachesThePagesOwnFile() throws {
        let size = CGSize(width: 120, height: 80)
        let pageFile = try TestImageData.encoded(as: .jpeg, pixelSize: size, picture: .photograph, hasAlphaChannel: false)
        let tiff = try TestImageData.encoded(as: .tiff, pixelSize: size, picture: .photograph, hasAlphaChannel: false)
        let copied = LazyPasteboardOwner([
            .tiff: tiff,
            .rtfd: try TestRichTextData.rtfd([.file(pageFile, named: "cat.jpg")])
        ])
        let board = copied.makePasteboard()
        defer { board.releaseGlobally() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: board, imageDirectory: directory, refusals: refusals)
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")

        // No text was copied, so the field enables Paste itself, and neither that nor
        // deciding what Paste does reads anything.
        XCTAssertTrue(textView.enablesPasteItself(pasteItem))
        XCTAssertEqual(MacReplyTextView.pasteAction(for: board), .attachImage)
        XCTAssertEqual(copied.provided, [])

        XCTAssertTrue(textView.answerPaste())

        let file = try XCTUnwrap(harness.model.pastedImageFiles.first)
        XCTAssertEqual(harness.model.pastedImageBatches, [1])
        XCTAssertEqual(file.lastPathComponent, "Pasted Image.jpeg")
        XCTAssertEqual(try Data(contentsOf: file), pageFile)
        XCTAssertEqual(copied.provided, [.rtfd])
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 0)
    }

    /// Rich text beside a picture is that picture's file only where it holds one file and
    /// nothing else. With words in it, it is rich text that was copied with a picture of
    /// itself, and the picture is taken from the TIFF: a photograph as a JPEG, where it was
    /// a PNG several times the size.
    ///
    /// Revert-check: taking the first file of any rich text in
    /// `MacPastedRichText.solePicturePreparation` (dropping `!contents.hasWords`) makes the bytes
    /// assertion fail; answering `lossless` always from `PastedImageEncoder.reencoded`
    /// makes the name and the type fail.
    func testPaste_ofAnImageWithRichTextThatIsNotItsFile_writesTheTIFFAgain() async throws {
        let size = CGSize(width: 120, height: 80)
        let otherFile = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 8, height: 8)])
        let tiff = try TestImageData.encoded(as: .tiff, pixelSize: size, picture: .photograph, hasAlphaChannel: false)
        let copied = pasteboard(
            image: (.tiff, tiff),
            richText: try TestRichTextData.rtfd([.words("A caption "), .file(otherFile, named: "icon.png")])
        )
        defer { copied.releaseGlobally() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())
        await textView.pastedPictureTask?.value

        let file = try XCTUnwrap(harness.model.pastedImageFiles.first)
        XCTAssertEqual(file.lastPathComponent, "Pasted Image.jpg")
        let written = try Data(contentsOf: file)
        XCTAssertNotEqual(written, otherFile)
        XCTAssertEqual(TestImageData.typeIdentifier(of: written), UTType.jpeg.identifier)
        XCTAssertEqual(TestImageData.pixelSizes(of: written), [size])
        XCTAssertEqual(refusals.count, 0)
    }

    /// The chat is asked before anything is read off the pasteboard, so a paste it cannot
    /// take costs nothing: the TIFF can be tens of megabytes.
    ///
    /// Revert-check: deleting `chatDropView.takesPaste` from the guard in
    /// `MacReplyTextView.attachPastedPictures` makes the `provided` assertion fail: the
    /// rich text is read, and the picture written, before the chat refuses it.
    func testPaste_ofAPicture_theChatCannotTake_readsNothing() throws {
        let size = CGSize(width: 24, height: 16)
        let pageFile = try TestImageData.encoded(as: .png, pixelSizes: [size])
        let copied = LazyPasteboardOwner([
            .tiff: try TestImageData.encoded(as: .tiff, pixelSizes: [size]),
            .rtfd: try TestRichTextData.rtfd([.file(pageFile, named: "cat.png")])
        ])
        let board = copied.makePasteboard()
        defer { board.releaseGlobally() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        harness.model.accepts = false
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: board, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertEqual(copied.provided, [])
        XCTAssertEqual(refusals.count, 1)
        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    // MARK: - Pictures copied as rich text

    /// A picture selected in a rich text view is copied as rich text that holds it and, as
    /// plain text, the mark that stands for it; the pasteboard has no image (measured
    /// 2026-11-14 on a text view's own copy). Left to the text view, the mark was typed into
    /// the reply and no picture was attached.
    ///
    /// Revert-check: answering `.pasteAsText` for `.only` in `ReplyFieldPastePolicy.action`
    /// makes this fail, and so does handing the chat nothing in the
    /// `.attachPicturesInRichText` case of `MacReplyTextView.answerPaste`.
    func testPaste_ofAPictureCopiedFromRichText_attachesIt_andTypesNothing() throws {
        let png = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 24, height: 16)])
        let parts: [TestRichTextData.Part] = [.file(png, named: "Picture.png")]
        let copied = pasteboard(text: TestRichTextData.plainText(parts), richText: try TestRichTextData.rtfd(parts))
        defer { copied.releaseGlobally() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertEqual(MacReplyTextView.pasteAction(for: copied), .attachPicturesInRichText)
        XCTAssertTrue(textView.answerPaste())

        let file = try XCTUnwrap(harness.model.pastedImageFiles.first)
        XCTAssertEqual(harness.model.pastedImageBatches, [1])
        XCTAssertEqual(file.lastPathComponent, "Pasted Image.png")
        XCTAssertEqual(try Data(contentsOf: file), png)
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 0)
    }

    /// Several pictures copied together go to the chat together: it holds one request at a
    /// time and would refuse the second. One that is a TIFF, as a picture pasted into a
    /// note is, is written again as the pasteboard's own TIFF is.
    ///
    /// Revert-check: handing the chat each file as it is written
    /// (`receivePastedImageFiles([file])` inside the loop of `attachPastedPictures`) makes
    /// the batch assertion fail.
    func testPaste_ofTwoPicturesCopiedFromRichText_attachesBothInOneRequest() async throws {
        let size = CGSize(width: 24, height: 16)
        let png = try TestImageData.encoded(as: .png, pixelSizes: [size])
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [size])
        let parts: [TestRichTextData.Part] = [
            .file(png, named: "a.png"), .words("\n"), .file(tiff, named: "Pasted Graphic.tiff")
        ]
        let copied = pasteboard(text: TestRichTextData.plainText(parts), richText: try TestRichTextData.rtfd(parts))
        defer { copied.releaseGlobally() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())
        await textView.pastedPictureTask?.value

        XCTAssertEqual(harness.model.pastedImageBatches, [2])
        XCTAssertEqual(harness.model.pastedImageFileExisted, [true, true])
        XCTAssertEqual(harness.model.pastedImageFiles.map(\.lastPathComponent), ["Pasted Image.png", "Pasted Image.png"])
        let written = try harness.model.pastedImageFiles.map { try Data(contentsOf: $0) }
        XCTAssertEqual(written.first, png)
        XCTAssertEqual(written.last.flatMap(TestImageData.typeIdentifier(of:)), UTType.png.identifier)
        XCTAssertEqual(written.last.map(TestImageData.pixelSizes(of:)), [size])
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 0)
    }

    /// Revert-check: deleting `PastedImageFile.remove(files)` after the refused
    /// `receivePastedImageFiles` in `MacReplyTextView.attachPastedPictures` makes this fail:
    /// both pictures stay in the temporary directory.
    func testPaste_ofTwoPictures_theChatHandsBack_removesBothFiles() throws {
        let png = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 24, height: 16)])
        let parts: [TestRichTextData.Part] = [.file(png, named: "a.png"), .file(png, named: "b.png")]
        let copied = pasteboard(text: TestRichTextData.plainText(parts), richText: try TestRichTextData.rtfd(parts))
        defer { copied.releaseGlobally() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        harness.model.takesDrops = false
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertEqual(harness.model.pastedImageFileExisted, [true, true])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertEqual(refusals.count, 1)
    }

    /// Rich text can hold any file. One that is no picture is not attached this way, and
    /// its mark is not typed either: the paste is refused.
    ///
    /// Revert-check: returning false from `MacReplyTextView.answerPaste` where no picture
    /// was found (leaving the paste to the text view, which types the mark) makes the first
    /// assertion fail.
    func testPaste_ofRichTextWhoseOnlyFileIsNoPicture_isRefused_andTypesNothing() throws {
        let parts: [TestRichTextData.Part] = [.file(Data("hello".utf8), named: "note.txt")]
        let copied = pasteboard(text: TestRichTextData.plainText(parts), richText: try TestRichTextData.rtfd(parts))
        defer { copied.releaseGlobally() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    /// Words copied with a picture among them are pasted as the words. The picture's mark
    /// is not: a text view pastes it as a character, which is sent with the mail.
    ///
    /// HONEST SCOPE: the field inserts the words itself here (`insertText`), where every
    /// other paste of text is the text view's own. That it replaces the selection and tells
    /// the composer is pinned; what it does while an input method is composing a word was
    /// not looked at.
    ///
    /// Revert-check: returning false for `.pasteTextWithoutPictureMarks` in
    /// `MacReplyTextView.answerPaste` makes the first assertion fail, and inserting the text
    /// as it came (without `removingPictureMarks`) makes the text assertions fail.
    func testPaste_ofWordsWithAPictureAmongThem_pastesTheWordsWithoutItsMark() throws {
        let png = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 24, height: 16)])
        let parts: [TestRichTextData.Part] = [.words("before "), .file(png, named: "p.png"), .words(" after")]
        let copied = pasteboard(text: TestRichTextData.plainText(parts), richText: try TestRichTextData.rtfd(parts))
        defer { copied.releaseGlobally() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello there")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)
        // " there" is selected, and the paste replaces it.
        textView.setSelectedRange(NSRange(location: 5, length: 6))

        XCTAssertTrue(textView.answerPaste())

        XCTAssertEqual(textView.string, "Hellobefore  after")
        XCTAssertEqual(harness.model.text, "Hellobefore  after")
        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(refusals.count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    /// A paste is taken where a drop is, so not while the chat's window has a sheet attached.
    /// The sheet does not keep Command-V from the field behind it: an alert has no paste of
    /// its own, and the command goes on to the main window's first responder.
    ///
    /// The drop view's ways in for a paste are asked one by one, then the field, which beeps
    /// and types nothing, whatever was copied: words too, which were still pasted into the
    /// draft behind the sheet when only the chat asked about it.
    ///
    /// Revert-check: asking `acceptsFiles()` in place of `takesPaste` in
    /// `MacDraftFileDropView.receivePastedFiles` or in `receivePastedImageFiles` makes the
    /// assertion on that one fail, and passing `windowHasSheet: false` in the drop view's
    /// `takesPaste` makes all three of its assertions fail. Deleting the `fieldTakesPaste`
    /// guard from `MacReplyTextView.answerPaste` makes the assertion on the words fail: the
    /// paste is left to the text view. Deleting `if disablesPaste(item) { return false }`
    /// from `validateUserInterfaceItem` is `ReplyFieldPasteSourceTests`' to catch.
    func testPaste_whileTheChatsWindowHasASheet_isRefused_andTakenOnceTheSheetIsGone() throws {
        let window = SheetStubWindow.make(identifier: nil, hasSheet: true)
        let harness = try Harness(window: window, text: "Hello")
        defer { harness.close() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = [URL(fileURLWithPath: "/tmp/One.pdf")]
        let copiedFiles = pasteboard(files: files)
        let copiedImage = pasteboard(image: (.png, Self.pngBytes))
        let copiedWords = pasteboard(text: "Some words")
        defer {
            copiedFiles.releaseGlobally()
            copiedImage.releaseGlobally()
            copiedWords.releaseGlobally()
        }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(
            pastingFrom: copiedFiles,
            imageDirectory: directory,
            refusals: refusals
        )
        let handedOver = try PastedImageFile.write(Self.pngBytes, fileExtension: "png", in: directory)
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let matchStyleItem = NSMenuItem(
            title: "Paste and Match Style",
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "V"
        )
        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")

        XCTAssertFalse(harness.dropView.receivePastedFiles(files))
        XCTAssertFalse(harness.dropView.takesPaste)
        XCTAssertFalse(harness.dropView.receivePastedImageFiles([handedOver]))
        PastedImageFile.remove([handedOver])
        XCTAssertTrue(textView.answerPaste())
        textView.pasteboardForPaste = { copiedImage }
        XCTAssertTrue(textView.answerPaste())
        textView.pasteboardForPaste = { copiedWords }
        XCTAssertTrue(textView.answerPaste())
        // The command is disabled there, for both spellings of it and for nothing else.
        XCTAssertTrue(textView.disablesPaste(pasteItem))
        XCTAssertTrue(textView.disablesPaste(matchStyleItem))
        XCTAssertFalse(textView.disablesPaste(copyItem))

        XCTAssertTrue(harness.model.drops.isEmpty)
        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertEqual(refusals.count, 3)
        XCTAssertEqual(textView.string, "Hello")

        // The premise: nothing but the sheet was in the way.
        window.stubbedSheet = nil
        XCTAssertTrue(harness.dropView.takesPaste)
        XCTAssertFalse(textView.disablesPaste(pasteItem))
        XCTAssertFalse(textView.answerPaste(), "Words are the text view's to paste again")
        textView.pasteboardForPaste = { copiedImage }
        XCTAssertTrue(textView.answerPaste())
        textView.pasteboardForPaste = { copiedFiles }
        XCTAssertTrue(textView.answerPaste())

        XCTAssertEqual(harness.model.pastedImageFiles.count, 1)
        XCTAssertEqual(harness.model.drops, [files])
        XCTAssertEqual(refusals.count, 3)
    }

    /// A screenshot taken to the clipboard is bytes with no file. They are written to a file
    /// of the app's own, which the chat is handed and removes once it has imported it.
    ///
    /// Revert-check: deleting the `receivePastedImageFiles` call from
    /// `MacReplyTextView.attachPastedPictures` makes this fail.
    func testPaste_ofACopiedImage_writesItToAFile_andHandsTheChatThatFile() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.png, Self.pngBytes))
        defer { copied.releaseGlobally() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        let file = try XCTUnwrap(harness.model.pastedImageFiles.first)
        XCTAssertEqual(harness.model.pastedImageFiles.count, 1)
        XCTAssertEqual(harness.model.pastedImageFileExisted, [true])
        XCTAssertEqual(file.lastPathComponent, "Pasted Image.png")
        XCTAssertEqual(try Data(contentsOf: file), Self.pngBytes)
        XCTAssertTrue(file.path.hasPrefix(directory.path))
        XCTAssertTrue(harness.model.drops.isEmpty)
        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(refusals.count, 0)
        harness.close()
    }

    /// Asked before the image is read or written, so a refusal leaves no file.
    ///
    /// The image is one the field can read. With bytes that are no image the paste is
    /// refused for that, whatever the chat says, and this would pin nothing about the chat.
    ///
    /// HONEST SCOPE: this pins the outcome, a refusal and no file left. With
    /// `chatDropView.takesPaste` deleted from the guard in
    /// `MacReplyTextView.attachPastedPictures` it still passes, because the file is then
    /// written, refused and removed. That nothing is read meanwhile is
    /// `testPaste_ofAPicture_theChatCannotTake_readsNothing`'s to pin.
    func testPaste_ofACopiedImage_theChatCannotTake_isRefused_andLeavesNoFile() throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 8, height: 8)])
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        harness.model.accepts = false
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertEqual(refusals.count, 1)
        harness.close()
    }

    /// The chat can still say no once it has the file: a second paste arrived first. The
    /// file is then the field's to remove.
    ///
    /// Revert-check: deleting `PastedImageFile.remove(files)` after the refused
    /// `receivePastedImageFiles` in `MacReplyTextView.attachPastedPictures` makes this fail:
    /// the image stays in the temporary directory with nothing left to remove it.
    func testPaste_ofACopiedImage_theChatHandsBack_removesItsFile() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        harness.model.takesDrops = false
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.png, Self.pngBytes))
        defer { copied.releaseGlobally() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertEqual(harness.model.pastedImageFileExisted, [true])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertEqual(refusals.count, 1)
        harness.close()
    }

    /// An app that copies an `NSImage` puts only TIFF on the pasteboard, and the draft's
    /// import does not take a `.tiff` as an image: written as it came, the picture was
    /// attached as a plain file, uncompressed. The field writes it as PNG.
    ///
    /// Revert-check: returning the TIFF as it came from `MacReplyTextView.image(on:)`
    /// (`Attachable(data: tiff, fileExtension: "tiff")`), without the
    /// `PastedImageEncoder.reencoded` step, makes the name and the type assertions fail.
    func testPaste_ofAnImageCopiedAsTIFF_writesItAsAPNG() async throws {
        let size = CGSize(width: 24, height: 16)
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [size])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())
        await textView.pastedPictureTask?.value

        let file = try XCTUnwrap(harness.model.pastedImageFiles.first)
        XCTAssertEqual(file.lastPathComponent, "Pasted Image.png")
        let written = try Data(contentsOf: file)
        XCTAssertEqual(TestImageData.typeIdentifier(of: written), UTType.png.identifier)
        XCTAssertEqual(TestImageData.pixelSizes(of: written), [size])
        XCTAssertEqual(refusals.count, 0)
    }

    func testPaste_ofAnImageCopiedAsTIFF_answersBeforeTheEncode_andEncodesOffTheMainThread() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: PasteRefusals())
        let gate = PasteEncodingGate()
        textView.reencodePastedPicture = { data in
            gate.run(data)
        }
        XCTAssertTrue(textView.answerPaste())
        XCTAssertTrue(harness.model.preparing)
        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        gate.release.signal()
        await textView.pastedPictureTask?.value
        XCTAssertEqual(gate.wasMainThread, false)
        XCTAssertFalse(harness.model.preparing)
        XCTAssertEqual(harness.model.pastedImageFiles.count, 1)
    }

    func testPaste_whileAPastedPictureIsPrepared_refusesAnotherPasteAndADrop() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)
        let gate = PasteEncodingGate()
        textView.reencodePastedPicture = { gate.run($0) }
        XCTAssertTrue(textView.answerPaste())
        XCTAssertFalse(harness.dropView.takesPaste)
        XCTAssertFalse(harness.dropView.receivePastedFiles([URL(fileURLWithPath: "/tmp/test.pdf")]))
        XCTAssertTrue(textView.answerPaste())
        XCTAssertEqual(refusals.count, 1)
        gate.release.signal()
        await textView.pastedPictureTask?.value
        XCTAssertEqual(harness.model.pastedImageFiles.count, 1)
    }

    func testPaste_ofAPreparedPicture_reachesTheChatItWasPastedInto() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: PasteRefusals())
        let gate = PasteEncodingGate()
        textView.reencodePastedPicture = { gate.run($0) }
        XCTAssertTrue(textView.answerPaste())
        var wrongChatCount = 0
        harness.dropView.onPasteImageFiles = { _ in wrongChatCount += 1; return true }
        gate.release.signal()
        await textView.pastedPictureTask?.value
        XCTAssertEqual(harness.model.pastedImageFiles.count, 1)
        XCTAssertEqual(wrongChatCount, 0)
    }

    func testPaste_ofAPreparedPicture_refusedAtTheHandoff_removesItsFilesAndBeeps() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)
        let gate = PasteEncodingGate()
        textView.reencodePastedPicture = { gate.run($0) }
        XCTAssertTrue(textView.answerPaste())
        harness.model.takesDrops = false
        gate.release.signal()
        await textView.pastedPictureTask?.value
        XCTAssertEqual(refusals.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertFalse(harness.model.preparing)
    }

    func testPaste_preparedPicture_afterChatReplacement_usesOriginalOwnedHandler() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)
        let gate = PasteEncodingGate()
        textView.reencodePastedPicture = { gate.run($0) }
        var originalCount = 0
        var replacementCount = 0
        harness.dropView.onPreparedPasteImageFiles = { files, generation in
            XCTAssertTrue(generation.isActive)
            originalCount += files.count
            PastedImageFile.remove(files)
            return true
        }
        XCTAssertTrue(textView.answerPaste())
        harness.dropView.onPreparedPasteImageFiles = { files, _ in
            replacementCount += files.count
            return true
        }
        gate.release.signal()
        await textView.pastedPictureTask?.value
        XCTAssertEqual(originalCount, 1)
        XCTAssertEqual(replacementCount, 0)
        XCTAssertEqual(refusals.count, 0)
        XCTAssertFalse(harness.model.preparing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testPaste_preparedPicture_refusedByOwnedHandler_removesFilesAndBeeps() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)
        harness.dropView.onPreparedPasteImageFiles = { _, _ in false }
        XCTAssertTrue(textView.answerPaste())
        await textView.pastedPictureTask?.value
        XCTAssertEqual(refusals.count, 1)
        XCTAssertFalse(harness.model.preparing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testPaste_quitWaitsForHeldEncodingAndOwnedHandoff() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let imageDirectory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: imageDirectory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: imageDirectory, refusals: PasteRefusals())
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let directory = ChatReplyComposerDirectory()
        let tracker = directory.draftWriteTracker
        let begin = harness.dropView.beginPreparingPastedPictures
        let end = harness.dropView.endPreparingPastedPictures
        harness.dropView.beginPreparingPastedPictures = {
            directory.beginPastedPicturePreparation(for: conversation.objectID)
            begin()
        }
        harness.dropView.endPreparingPastedPictures = {
            end()
            directory.endPastedPicturePreparation(for: conversation.objectID)
        }
        let gate = PasteEncodingGate()
        textView.reencodePastedPicture = { gate.run($0) }
        let handoffGate = SingleFireContinuationGate<Bool>()
        var handoffStarted = false
        defer { gate.release.signal(); handoffGate.resume(returning: true) }
        harness.dropView.onPreparedPasteImageFiles = { files, _ in
            handoffStarted = true
            _ = await withCheckedContinuation { continuation in
                if let value = handoffGate.install(continuation) {
                    continuation.resume(returning: value)
                }
            }
            PastedImageFile.remove(files)
            return true
        }
        XCTAssertTrue(textView.answerPaste())
        XCTAssertEqual(tracker.outstandingWriteCount, 1)
        var quitFinished = false
        let quit = Task { @MainActor in await tracker.waitUntilIdle(); quitFinished = true }
        for _ in 0..<500 {
            if tracker.idleWaiterCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tracker.idleWaiterCount, 1)
        XCTAssertFalse(quitFinished)
        gate.release.signal()
        for _ in 0..<500 {
            if handoffStarted { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(handoffStarted)
        XCTAssertEqual(tracker.outstandingWriteCount, 1)
        XCTAssertFalse(quitFinished)
        handoffGate.resume(returning: true)
        await textView.pastedPictureTask?.value
        await quit.value
        XCTAssertTrue(quitFinished)
        XCTAssertEqual(tracker.outstandingWriteCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: imageDirectory.path), [])
    }

    func testPaste_accountClose_drainsPreparationAndRefusesFiles() async throws {
        try await checkAccountClose(reopen: false)
    }

    func testPaste_accountCloseAndReopen_cannotAdoptOldPreparation() async throws {
        try await checkAccountClose(reopen: true)
    }

    private func checkAccountClose(reopen: Bool) async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let imageDirectory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: imageDirectory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: imageDirectory, refusals: refusals)
        let gate = PasteEncodingGate()
        let registry = AttachmentAccountWorkRegistry()
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let composerDirectory = ChatReplyComposerDirectory()
        let begin = harness.dropView.beginPreparingPastedPictures
        let end = harness.dropView.endPreparingPastedPictures
        harness.dropView.beginPreparingPastedPictures = {
            composerDirectory.beginPastedPicturePreparation(for: conversation.objectID)
            begin()
        }
        harness.dropView.endPreparingPastedPictures = {
            end()
            composerDirectory.endPastedPicturePreparation(for: conversation.objectID)
        }
        textView.pastedPictureRegistry = registry
        textView.reencodePastedPicture = { data in
            let encoded = gate.run(data)
            while !Task<Never, Never>.isCancelled { Thread.sleep(forTimeInterval: 0.001) }
            return encoded
        }
        XCTAssertTrue(textView.answerPaste())
        XCTAssertEqual(registry.activeOperationCount, 1)
        XCTAssertEqual(composerDirectory.draftWriteTracker.outstandingWriteCount, 1)
        while gate.wasMainThread == nil { await Task.yield() }
        var drainReturned = false
        let drain = Task { await registry.cancelAndAwaitAll(); drainReturned = true }
        while registry.captureAdmissionToken() != nil { await Task.yield() }
        XCTAssertFalse(drainReturned)
        if reopen { XCTAssertFalse(registry.reopenAdmission()) }
        gate.release.signal()
        await drain.value
        await textView.pastedPictureTask?.value
        XCTAssertEqual(registry.activeOperationCount, 0)
        XCTAssertFalse(composerDirectory.draftWriteTracker.hasOutstandingWrites)
        if reopen { XCTAssertTrue(registry.reopenAdmission()) }
        XCTAssertFalse(harness.model.preparing)
        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(refusals.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: imageDirectory.path), [])
    }

    func testPaste_whenPictureEncodingFails_endsPreparationAndBeeps() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow())
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)
        textView.reencodePastedPicture = { _ in nil }
        XCTAssertTrue(textView.answerPaste())
        await textView.pastedPictureTask?.value
        XCTAssertFalse(harness.model.preparing)
        XCTAssertEqual(refusals.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testPaste_ofAPreparedPicture_whenSheetAppears_removesFilesAndBeeps() async throws {
        let tiff = try TestImageData.encoded(as: .tiff, pixelSizes: [CGSize(width: 24, height: 16)])
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, tiff))
        defer { copied.releaseGlobally() }
        let window = SheetStubWindow.make(identifier: nil, hasSheet: false)
        let harness = try Harness(window: window)
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)
        let gate = PasteEncodingGate()
        textView.reencodePastedPicture = { gate.run($0) }
        XCTAssertTrue(textView.answerPaste())
        window.stubbedSheet = NSWindow()
        gate.release.signal()
        await textView.pastedPictureTask?.value
        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(refusals.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertFalse(harness.model.preparing)
    }

    /// Bytes on the pasteboard under TIFF's name that are no picture: nothing is written and
    /// nothing is handed to the chat, whose import would name a file it "could not read".
    ///
    /// Revert-check: falling back to the bytes as they came in `MacReplyTextView.image(on:)`,
    /// where `PastedImageEncoder.reencoded` answers nil, makes this fail.
    func testPaste_ofATIFFThatIsNoImage_isRefused_andLeavesNoFile() throws {
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let copied = pasteboard(image: (.tiff, Self.pngBytes))
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)

        XCTAssertTrue(textView.answerPaste())

        XCTAssertTrue(harness.model.pastedImageFiles.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertEqual(refusals.count, 1)
    }

    /// The field shows a few lines of a long draft, and its text view is as tall as all of
    /// it. The chat is looked for under the part on screen: the middle of the whole text is
    /// outside the window, where there is no chat, and the paste was refused.
    ///
    /// Revert-check: taking the middle of `bounds`, in place of `visibleRect`, in
    /// `MacReplyTextView.chatDropView` makes the last two assertions fail.
    func testPaste_intoALongDraftScrolledToItsStart_stillFindsTheChat() throws {
        let draft = Array(repeating: "A line of a long reply", count: 80).joined(separator: "\n")
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = [URL(fileURLWithPath: "/tmp/One.pdf")]
        let copied = pasteboard(files: files)
        defer { copied.releaseGlobally() }
        let harness = try Harness(window: try makeTestHostWindow(), text: draft)
        defer { harness.close() }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: copied, imageDirectory: directory, refusals: refusals)
        let container = try XCTUnwrap(textView.textContainer)
        textView.layoutManager?.ensureLayout(for: container)
        textView.sizeToFit()
        textView.scroll(.zero)

        // The premise: the field shows some of the text, the text is far taller than that,
        // and its middle is not over the chat.
        XCTAssertGreaterThan(textView.visibleRect.height, 0)
        XCTAssertGreaterThan(textView.bounds.height, textView.visibleRect.height * 4)
        let middleOfTheText = textView.convert(
            NSPoint(x: textView.bounds.midX, y: textView.bounds.midY),
            to: nil
        )
        let chat = harness.dropView.convert(harness.dropView.bounds, to: nil)
        XCTAssertFalse(chat.contains(middleOfTheText))

        XCTAssertTrue(textView.answerPaste())

        XCTAssertEqual(harness.model.drops, [files])
        XCTAssertEqual(refusals.count, 0)
    }

    /// A text view enables Paste for what it reads itself, and this one reads no images.
    ///
    /// Revert-check: answering false from `MacReplyTextView.enablesPasteItself` makes the
    /// first assertion fail: with only an image copied, Paste is disabled and Command-V
    /// never reaches the field.
    ///
    /// HONEST SCOPE: the field's own answer is asked (`enablesPasteItself`), not
    /// `validateUserInterfaceItem`. Where the field has none, the text view answers from the
    /// pasteboard the user copies to, and a test must not depend on that; that the override
    /// asks the field first is `ReplyFieldPasteSourceTests`' to pin.
    func testPasteCommand_isEnabledByTheFieldForACopiedImage_andLeftToTheTextViewOtherwise() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = pasteboard(image: (.png, Self.pngBytes))
        let words = pasteboard(text: "Some words")
        defer {
            image.releaseGlobally()
            words.releaseGlobally()
        }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(pastingFrom: image, imageDirectory: directory, refusals: refusals)
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")

        XCTAssertTrue(textView.enablesPasteItself(pasteItem))
        XCTAssertFalse(textView.enablesPasteItself(copyItem))
        textView.pasteboardForPaste = { words }
        XCTAssertFalse(textView.enablesPasteItself(pasteItem))
        harness.close()
    }

    /// What the field makes of a pasteboard: what Paste does with it (`pasteAction(for:)`),
    /// and whether the field answers for the command itself (`fieldEnablesPaste(for:)`),
    /// which it does only where the kinds alone say Paste attaches something.
    ///
    /// Revert-check: dropping `.tiff` from `MacReplyTextView.pastedImageTypes` makes the
    /// TIFF assertions fail: a selection copied in Preview would paste as nothing. Passing
    /// `textIsOnlyTheCopiedAddress: false` in `MacReplyTextView.pasteAction` makes the
    /// picture copied with its address fail, and comparing the text with itself in
    /// `textIsOnlyTheAddress(on:)` (`address: pasteboard.string(forType: .string)`) makes
    /// the words copied with a picture and a link fail. Answering `carries.files` alone
    /// from `MacReplyTextView.fieldEnablesPaste(for:)` makes its picture assertions fail:
    /// with only an image copied, Paste is disabled. Passing
    /// `carriesRichTextWithAttachments: false` in `MacReplyTextView.pasteAction` makes the
    /// two rich text assertions fail: the marks are typed.
    func testPasteAction_isReadFromWhatThePasteboardHas() throws {
        let files = pasteboard(files: [URL(fileURLWithPath: "/tmp/One.pdf")], text: "One.pdf")
        let words = pasteboard(text: "Some words")
        let png = pasteboard(image: (.png, Self.pngBytes))
        let tiff = pasteboard(image: (.tiff, Self.pngBytes))
        let jpeg = pasteboard(image: (NSPasteboard.PasteboardType("public.jpeg"), Self.pngBytes))
        let nothing = pasteboard()
        // Copy Image in a web view: the picture, and its address as the text and the URL.
        let pictureWithItsAddress = pasteboard(
            text: Self.pictureAddress,
            image: (.tiff, Self.pngBytes),
            address: Self.pictureAddress
        )
        let wordsWithAPictureAndALink = pasteboard(
            text: "A cat",
            image: (.tiff, Self.pngBytes),
            address: Self.pictureAddress
        )
        // Text that reads as an address on a pasteboard that carries no URL is words.
        let addressAsWordsWithAPicture = pasteboard(text: Self.pictureAddress, image: (.png, Self.pngBytes))
        let addressAlone = pasteboard(text: Self.pictureAddress, address: Self.pictureAddress)
        // Rich text that can hold pictures, and the plain text a text view writes with it.
        let picture: TestRichTextData.Part = .file(Self.pngBytes, named: "Picture.png")
        let copiedInAWebView = pasteboard(image: (.tiff, Self.pngBytes), richText: try TestRichTextData.rtfd([picture]))
        let pictureInRichText = pasteboard(
            text: TestRichTextData.plainText([picture]),
            richText: try TestRichTextData.rtfd([picture])
        )
        let wordsAroundAPicture = pasteboard(
            text: TestRichTextData.plainText([.words("A cat: "), picture]),
            richText: try TestRichTextData.rtfd([.words("A cat: "), picture])
        )
        let richWords = pasteboard(text: "Some words", richText: try TestRichTextData.rtfd([.words("Some words")]))
        // A mark in text that came with no rich text stands for nothing.
        let markAlone = pasteboard(text: TestRichTextData.plainText([picture]))
        defer {
            [
                files, words, png, tiff, jpeg, nothing,
                pictureWithItsAddress, wordsWithAPictureAndALink, addressAsWordsWithAPicture, addressAlone,
                copiedInAWebView, pictureInRichText, wordsAroundAPicture, richWords, markAlone
            ].forEach { $0.releaseGlobally() }
        }

        XCTAssertEqual(MacReplyTextView.pasteAction(for: files), .attachFiles)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: words), .pasteAsText)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: png), .attachImage)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: tiff), .attachImage)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: jpeg), .attachImage)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: nothing), .pasteAsText)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: pictureWithItsAddress), .attachImage)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: wordsWithAPictureAndALink), .pasteAsText)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: addressAsWordsWithAPicture), .pasteAsText)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: addressAlone), .pasteAsText)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: copiedInAWebView), .attachImage)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: pictureInRichText), .attachPicturesInRichText)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: wordsAroundAPicture), .pasteTextWithoutPictureMarks)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: richWords), .pasteAsText)
        XCTAssertEqual(MacReplyTextView.pasteAction(for: markAlone), .pasteAsText)

        XCTAssertTrue(MacReplyTextView.fieldEnablesPaste(for: files))
        XCTAssertTrue(MacReplyTextView.fieldEnablesPaste(for: png))
        XCTAssertTrue(MacReplyTextView.fieldEnablesPaste(for: tiff))
        XCTAssertTrue(MacReplyTextView.fieldEnablesPaste(for: jpeg))
        XCTAssertFalse(MacReplyTextView.fieldEnablesPaste(for: words))
        XCTAssertFalse(MacReplyTextView.fieldEnablesPaste(for: nothing))
        // Text beside the picture: the text view's to answer, whatever the text turns out
        // to be when a paste reads it.
        XCTAssertFalse(MacReplyTextView.fieldEnablesPaste(for: pictureWithItsAddress))
        XCTAssertFalse(MacReplyTextView.fieldEnablesPaste(for: wordsWithAPictureAndALink))
        XCTAssertFalse(MacReplyTextView.fieldEnablesPaste(for: addressAlone))
        // No text beside the web view's picture, so that one is the field's to enable; the
        // rich text ones carry text, which the text view enables Paste for.
        XCTAssertTrue(MacReplyTextView.fieldEnablesPaste(for: copiedInAWebView))
        XCTAssertFalse(MacReplyTextView.fieldEnablesPaste(for: pictureInRichText))
        XCTAssertFalse(MacReplyTextView.fieldEnablesPaste(for: wordsAroundAPicture))
    }

    /// The Edit menu is validated with no paste asked for, so validating Paste reads nothing
    /// off the pasteboard: not the picture, and not the text and the URL beside it, which is
    /// what a paste reads to tell a picture's address from words. The pasteboards here give
    /// their data when it is asked for, which is how a read shows.
    ///
    /// A picture copied with its address is then the text view's to enable Paste for, and it
    /// does: such a pasteboard carries kinds this text view reads.
    ///
    /// HONEST SCOPE: the text view's own validation is not run, because it reads the
    /// pasteboard the user copies to. What is asked is whether it has a kind to read among
    /// those such a pasteboard says it has (`preferredPasteboardType`, given the pasteboard's
    /// own `types`: the text view knows plain text by its older name, which a pasteboard
    /// lists beside the newer one and `.string` alone does not). Whether macOS 27 shows its
    /// alert for a read like the one this keeps out of validation was not measured.
    ///
    /// Revert-check: asking `Self.pasteAction(for: pasteboardForPaste()) != .pasteAsText` in
    /// `MacReplyTextView.enablesPasteItself`, as it first did, makes the assertions on the
    /// picture copied with its address fail: the field answers for the command, having read
    /// the text and the URL.
    func testPasteValidation_readsNothingOffThePasteboard_andLeavesAPictureWithTextToTheTextView() throws {
        let harness = try Harness(window: try makeTestHostWindow(), text: "Hello")
        defer { harness.close() }
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Copy Image in a web view: the picture, and its address as the text and the URL.
        let picture = LazyPasteboardOwner([
            .tiff: Self.pngBytes,
            .URL: Data(Self.pictureAddress.utf8),
            .string: Data(Self.pictureAddress.utf8)
        ])
        let pictureBoard = picture.makePasteboard()
        let pictureAlone = LazyPasteboardOwner([.tiff: Self.pngBytes])
        let pictureAloneBoard = pictureAlone.makePasteboard()
        defer {
            pictureBoard.releaseGlobally()
            pictureAloneBoard.releaseGlobally()
        }
        let refusals = PasteRefusals()
        let textView = try harness.replyTextView(
            pastingFrom: pictureBoard,
            imageDirectory: directory,
            refusals: refusals
        )
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let matchStyleItem = NSMenuItem(
            title: "Paste and Match Style",
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "V"
        )

        XCTAssertFalse(textView.enablesPasteItself(pasteItem))
        XCTAssertFalse(textView.enablesPasteItself(matchStyleItem))
        XCTAssertEqual(picture.provided, [])
        // Left to the text view, which has something to read beside the picture, and so
        // enables Paste. A picture alone it does not read: that one is the field's to enable.
        XCTAssertNotNil(
            textView.preferredPasteboardType(from: pictureBoard.types ?? [], restrictedToTypesFrom: nil)
        )
        XCTAssertNil(
            textView.preferredPasteboardType(from: pictureAloneBoard.types ?? [], restrictedToTypesFrom: nil)
        )

        textView.pasteboardForPaste = { pictureAloneBoard }
        XCTAssertTrue(textView.enablesPasteItself(pasteItem))
        XCTAssertEqual(picture.provided, [])
        XCTAssertEqual(pictureAlone.provided, [])

        // The premise: a read does show here, and a paste is what makes it.
        XCTAssertEqual(MacReplyTextView.pasteAction(for: pictureBoard), .attachImage)
        XCTAssertTrue(picture.provided.contains(.string))
        XCTAssertTrue(picture.provided.contains(.URL))
    }

    /// What Paste would do is decided before the chat is asked whether it can take a
    /// picture, so deciding it reads no picture and no rich text, and it reads the text only
    /// off a pasteboard that carries a picture and a URL with it, or rich text that can hold
    /// pictures: cells copied from a spreadsheet can be long. The pasteboards here give
    /// their data when it is asked for, which is how a read shows.
    ///
    /// Revert-check: reading the image in `MacReplyTextView.carriedKinds(on:)`
    /// (`image: image(on: pasteboard) != nil`) makes the cells' assertion and the
    /// picture's TIFF assertion fail: each pasteboard was asked for its TIFF.
    /// Dropping the `availableType(from: [.URL])` guard from `textIsOnlyTheAddress(on:)`
    /// makes the cells' assertion fail: their text is read. Asking
    /// `MacPastedRichText.contents(on:)` to decide (`carriesRichTextWithAttachments:` from
    /// what the RTFD holds) makes the rich text's assertion fail: the RTFD is read.
    func testPasteAction_readsNoPicture_andTheTextOnlyWhereItDecides() throws {
        let cells = LazyPasteboardOwner([.string: Data("A1\tB1".utf8), .tiff: Self.pngBytes])
        let cellsBoard = cells.makePasteboard()
        let picture = LazyPasteboardOwner([
            .tiff: Self.pngBytes,
            .URL: Data(Self.pictureAddress.utf8),
            .string: Data(Self.pictureAddress.utf8)
        ])
        let pictureBoard = picture.makePasteboard()
        let mark = TestRichTextData.plainText([.file(Self.pngBytes, named: "Picture.png")])
        let richText = LazyPasteboardOwner([
            .string: Data(mark.utf8),
            .rtfd: try TestRichTextData.rtfd([.file(Self.pngBytes, named: "Picture.png")])
        ])
        let richTextBoard = richText.makePasteboard()
        defer {
            cellsBoard.releaseGlobally()
            pictureBoard.releaseGlobally()
            richTextBoard.releaseGlobally()
        }

        XCTAssertEqual(MacReplyTextView.pasteAction(for: cellsBoard), .pasteAsText)
        XCTAssertEqual(cells.provided, [])

        XCTAssertEqual(MacReplyTextView.pasteAction(for: richTextBoard), .attachPicturesInRichText)
        XCTAssertEqual(richText.provided, [.string])

        XCTAssertEqual(MacReplyTextView.pasteAction(for: pictureBoard), .attachImage)
        XCTAssertFalse(picture.provided.contains(.tiff))
        // The premise: a read does show here.
        XCTAssertTrue(picture.provided.contains(.string))
        XCTAssertEqual(cellsBoard.data(forType: .tiff), Self.pngBytes)
        XCTAssertEqual(cells.provided, [.tiff])
    }

    /// Whoever imports a request removes the files the app wrote only to carry it. A request
    /// with nothing to import has no import to end, so its files go as it is taken.
    ///
    /// HONEST SCOPE: as for the picker's other tests here, nothing is imported: an import
    /// would write to this host's attachment folder, which is the real app's. That a
    /// request's files are also removed when its import ends is `ReplyFieldPasteSourceTests`'
    /// to pin.
    ///
    /// Revert-check: deleting `PastedImageFile.remove(drop.temporaryFiles)` from the
    /// `guard !drop.fileURLs.isEmpty` in `AttachmentPicker.importDroppedFiles` makes this
    /// fail.
    func testPicker_takingARequestWithNothingToImport_removesItsTemporaryFiles() async throws {
        let directory = try makePasteDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PastedImageFile.write(Self.pngBytes, fileExtension: "png", in: directory)
        let model = PickerModel()
        let harness = PickerHarness(window: try makeTestHostWindow(), model: model)
        defer { harness.close() }

        model.fileDrop = DraftFileDrop(fileURLs: [], unsupportedFilenames: [], temporaryFiles: [file])

        try await harness.waitUntil { model.fileDrop == nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    // MARK: - The picker and a pending drop

    /// A drop the composer took is the picker's to import. One that reaches the picker while
    /// an import runs waits for that import to end; it is not cleared and forgotten, which
    /// is what the picker did with it before: the files had left the user's pointer and
    /// nothing was attached or said.
    ///
    /// HONEST SCOPE: the drop here holds no files, so taking it imports nothing: an import
    /// would write to this host's attachment folder, which is the real app's, and a drop's
    /// alert would be presented on the test's window. What is pinned is when the picker
    /// takes the request, seen by the request being cleared.
    ///
    /// Revert-check: clearing the request above the guard in
    /// `AttachmentPicker.importPendingFileDropIfIdle` makes the first assertion fail;
    /// deleting the `.onChange(of: isProcessing)` from `AttachmentPicker.body` makes the
    /// wait fail.
    func testPicker_givenADropDuringAnImport_keepsIt_andTakesItWhenTheImportEnds() async throws {
        let model = PickerModel()
        let harness = PickerHarness(window: try makeTestHostWindow(), model: model)
        defer { harness.close() }
        let drop = DraftFileDrop(fileURLs: [], unsupportedFilenames: [])

        model.isProcessing = true
        model.fileDrop = drop
        harness.settle()
        XCTAssertEqual(model.fileDrop, drop)

        model.isProcessing = false
        try await harness.waitUntil { model.fileDrop == nil }
    }

    /// Revert-check: deleting the `.onChange(of: fileDrop.wrappedValue…)` from
    /// `AttachmentPicker.body` makes this fail.
    func testPicker_givenADropWhileIdle_takesIt() async throws {
        let model = PickerModel()
        let harness = PickerHarness(window: try makeTestHostWindow(), model: model)
        defer { harness.close() }

        model.fileDrop = DraftFileDrop(fileURLs: [], unsupportedFilenames: [])

        try await harness.waitUntil { model.fileDrop == nil }
    }

    /// A drop taken while no picker was on screen is still the composer's only copy of it,
    /// and the composer takes no other until it is gone.
    ///
    /// Revert-check: dropping `initial: true` from the picker's `onChange` makes this fail.
    func testPicker_comingOnScreenWithADropPending_takesIt() async throws {
        let model = PickerModel()
        model.fileDrop = DraftFileDrop(fileURLs: [], unsupportedFilenames: [])
        let harness = PickerHarness(window: try makeTestHostWindow(), model: model)
        defer { harness.close() }

        try await harness.waitUntil { model.fileDrop == nil }
    }

    // MARK: - The stand-in drag

    /// A named pasteboard is the pasteboard server's and outlives the test that made it. The
    /// stand-in drag releases its own as it goes.
    ///
    /// Revert-check: deleting the `deinit` from `FakeDraggingInfo` makes the second
    /// assertion fail.
    func testFakeDrag_releasesItsPasteboard_whenItIsGone() {
        var name: NSPasteboard.Name?
        autoreleasepool {
            let drag = FakeDraggingInfo.files([URL(fileURLWithPath: "/tmp/One.pdf")], in: nil)
            name = drag.draggingPasteboard.name
            XCTAssertTrue(MacDraftFileDropView.carriesFiles(NSPasteboard(name: drag.draggingPasteboard.name)))
        }

        let after = NSPasteboard(name: name!)
        XCTAssertFalse(MacDraftFileDropView.carriesFiles(after))
        after.releaseGlobally()
    }

    // MARK: - The import of a dropped file

    /// Why a drop's import does not ask for a security scope. In the Mac's sandbox a file URL
    /// that came from no picker opens none, so the pickers' rule refuses it before reading
    /// anything; told a scope is only taken if offered, the import goes on to read the file.
    ///
    /// The file is larger than a draft may hold, so the import that goes on stops at its size
    /// check and neither case writes anything: this host's attachment folder is the real
    /// app's.
    ///
    /// Revert-check: making `SecurityScope.ifOffered.allowsReading` answer
    /// `didStartAccessing` makes the second import report "could not be read" and this fail.
    func testImport_ofAFileWithNoSecurityScope_isRefusedForAPicker_andReadForADrop() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacDraftFileDropViewTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Huge.pdf")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        // Sparse: 26 MB of size and no bytes on disk.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(DraftAttachmentImport.maximumTotalBytes) + 1024 * 1024)
        try handle.close()
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()

        var failuresByScope: [[String]] = []
        for scope in [DocumentAttachmentImporter.SecurityScope.required, .ifOffered] {
            var operation: Task<Void, Never>?
            var failures: [String] = []
            var attachments: [Attachment] = []
            DocumentAttachmentImporter(
                attachments: Binding(get: { attachments }, set: { attachments = $0 }),
                viewContext: context,
                onProcessingChanged: { _ in },
                onOperationChanged: { if let started = $0 { operation = started } },
                onImportFailures: { failures = $0 },
                registry: AttachmentAccountWorkRegistry(),
                securityScope: scope
            )
            .importDocuments(at: [url])
            let started = try XCTUnwrap(operation, "The import did not start")
            await started.value
            XCTAssertTrue(attachments.isEmpty)
            failuresByScope.append(failures)
        }

        XCTAssertEqual(
            failuresByScope.first,
            [DraftAttachmentImport.ImportError.unreadable(filename: "Huge.pdf").localizedDescription]
        )
        XCTAssertEqual(failuresByScope.last?.count, 1)
        XCTAssertTrue(
            failuresByScope.last?.first?.contains("would exceed the 25 MB") == true,
            "\(failuresByScope)"
        )
    }
}

// MARK: - Harness

private final class PickerModel: ObservableObject {
    @Published var attachments: [Attachment] = []
    @Published var isProcessing = false
    @Published var fileDrop: DraftFileDrop?
}

/// The Mac composer's attachment picker, with a composer's bindings.
private struct PickerStandIn: View {
    @ObservedObject var model: PickerModel

    var body: some View {
        AttachmentPicker(
            attachments: $model.attachments,
            isProcessing: $model.isProcessing,
            style: .plusMenu(diameter: 28),
            fileDrop: $model.fileDrop
        )
    }
}

@MainActor
private final class PickerHarness {
    private let host: MacOffscreenHost

    init(window: NSWindow, model: PickerModel) {
        host = MacOffscreenHost(
            window: window,
            size: CGSize(width: 100, height: 100),
            rootView: PickerStandIn(model: model)
        )
        settle()
    }

    /// Lets SwiftUI finish its update and run the `onChange` actions it owes.
    func settle() {
        host.settle()
    }

    func waitUntil(
        timeout: TimeInterval = 5,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                return XCTFail("The condition was not met in \(timeout) s")
            }
            host.hostingView.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    func close() {
        host.close()
    }
}

/// How many pastes the reply field refused, where the app beeps.
private final class PasteRefusals {
    var count = 0
}

/// Owns a pasteboard of the test's own whose data is given only when it is asked for, and
/// keeps what was asked for: how a test sees which kinds a piece of code read.
private final class LazyPasteboardOwner: NSObject, NSPasteboardTypeOwner {
    private let data: [NSPasteboard.PasteboardType: Data]
    private(set) var provided: [NSPasteboard.PasteboardType] = []

    init(_ data: [NSPasteboard.PasteboardType: Data]) {
        self.data = data
    }

    /// A pasteboard that says it has every kind this owner holds, and has been given none.
    /// The test releases it, and keeps this owner alive while it reads.
    func makePasteboard() -> NSPasteboard {
        let pasteboard = FakeDraggingInfo.pasteboard(holding: [])
        pasteboard.declareTypes(Array(data.keys), owner: self)
        return pasteboard
    }

    func pasteboard(_ sender: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) {
        provided.append(type)
        if let bytes = data[type] {
            sender.setData(bytes, forType: type)
        }
    }
}

private final class PasteEncodingGate: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var mainThread: Bool?
    var wasMainThread: Bool? { lock.lock(); defer { lock.unlock() }; return mainThread }
    func run(_ data: Data) -> PastedImageEncoder.Attachable? {
        lock.lock(); mainThread = Thread.isMainThread; lock.unlock()
        release.wait()
        return PastedImageEncoder.reencoded(from: data)
    }
}

private final class DropModel: ObservableObject {
    var text: String
    var accepts = true
    var preparing = false
    var takesDrops = true
    var drops: [[URL]] = []
    /// The files of pasted images the chat was handed, and whether each was on disk then.
    var pastedImageFiles: [URL] = []
    var pastedImageFileExisted: [Bool] = []
    /// How many files each paste handed over: the pictures of one paste come together.
    var pastedImageBatches: [Int] = []

    init(text: String) {
        self.text = text
    }
}

private struct StandInWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> LayoutAwareWKWebView {
        let webView = LayoutAwareWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        // As a preview card's is.
        webView.makeNonInteractive()
        return webView
    }

    func updateNSView(_ webView: LayoutAwareWKWebView, context: Context) {}
}

/// A stand-in for the chat column: something in front (a web view, the real reply field) and
/// the real drop view behind, applied with the modifier `ChatView` uses.
private struct ChatStandIn: View {
    let model: DropModel
    let chatSize: CGSize
    let hasDropView: Bool
    let hasWebView: Bool

    var body: some View {
        let chat = VStack(spacing: 0) {
            if hasWebView {
                StandInWebView().frame(height: 60)
            }
            Spacer(minLength: 0)
            MacReplyTextField(
                text: Binding(get: { model.text }, set: { model.text = $0 }),
                fontSize: 13,
                maximumLineCount: 5,
                accessibilityLabel: MessageFieldPolicy.placeholder,
                focusBridge: ReplyFieldFocusBridge(),
                canSend: { _ in true },
                onSend: {},
                onCancel: {}
            )
        }
        .frame(width: chatSize.width, height: chatSize.height)

        if hasDropView {
            chat.macDraftFileDrop(
                acceptsFiles: { model.accepts && !model.preparing },
                onDropFiles: { urls in
                    model.drops.append(urls)
                    return model.takesDrops
                },
                onPasteImageFiles: { files in
                    model.pastedImageBatches.append(files.count)
                    for file in files {
                        model.pastedImageFiles.append(file.url)
                        model.pastedImageFileExisted.append(FileManager.default.fileExists(atPath: file.url.path))
                    }
                    return model.takesDrops
                },
                beginPreparingPastedPictures: { model.preparing = true },
                endPreparingPastedPictures: { model.preparing = false }
            )
        } else {
            chat
        }
    }
}

@MainActor
private final class Harness {
    nonisolated static let size = CGSize(width: 400, height: 300)

    let model: DropModel
    private let host: MacOffscreenHost
    private let foundDropView: MacDraftFileDropView?

    init(
        window: NSWindow,
        text: String = "",
        chatSize: CGSize = Harness.size,
        hasDropView: Bool = true,
        hasWebView: Bool = false
    ) throws {
        let model = DropModel(text: text)
        self.model = model
        host = MacOffscreenHost(
            window: window,
            size: Self.size,
            rootView: ChatStandIn(
                model: model,
                chatSize: chatSize,
                hasDropView: hasDropView,
                hasWebView: hasWebView
            )
        )
        // SwiftUI builds its AppKit views on a later turn of the run loop.
        host.waitForView(MacReplyTextView.self)
        foundDropView = host.first(MacDraftFileDropView.self)
        if hasDropView {
            _ = try XCTUnwrap(foundDropView, "The drop view was not built")
        } else {
            XCTAssertNil(foundDropView)
        }
    }

    /// The window the chat is in, for the stand-in drags.
    var window: NSWindow {
        host.window
    }

    var dropView: MacDraftFileDropView {
        // Checked in `init` wherever a test asked for one.
        foundDropView!
    }

    func replyTextView() throws -> MacReplyTextView {
        try XCTUnwrap(host.first(MacReplyTextView.self), "The field's text view was not built")
    }

    /// The reply field's text view, set to paste from `pasteboard` and never from what the
    /// user has copied, to write a pasted image under `imageDirectory`, and to count its
    /// refusals where the app would beep.
    func replyTextView(
        pastingFrom pasteboard: NSPasteboard,
        imageDirectory: URL,
        refusals: PasteRefusals
    ) throws -> MacReplyTextView {
        let textView = try replyTextView()
        textView.pasteboardForPaste = { pasteboard }
        textView.pastedImageDirectory = { imageDirectory }
        textView.refusePaste = { refusals.count += 1 }
        return textView
    }

    func webView() throws -> LayoutAwareWKWebView {
        try XCTUnwrap(host.first(LayoutAwareWKWebView.self), "The web view was not built")
    }

    func close() {
        host.close()
    }
}
#endif
