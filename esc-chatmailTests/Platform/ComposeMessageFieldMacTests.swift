#if os(macOS)
import AppKit
import Contacts
import SwiftUI
import XCTest
@testable import esc_chatmail

/// Mounts the New Message sheet's two production input sections, without presenting the
/// sheet or asking for access to Contacts. All sends go to a recording coordinator.
@MainActor
final class ComposeMessageFieldMacTests: XCTestCase {
    private final class Actions {
        var onSendSuccess: () -> Void = {}
        var cancels = 0
        var fileDrops = 0
    }

    private struct Fields: View {
        let model: ComposeViewModel
        let bridge: ReplyFieldFocusBridge
        let actions: Actions
        @FocusState private var focus: ComposeView.FocusField?
        @State private var rowHeight: CGFloat = 0

        init(model: ComposeViewModel, bridge: ReplyFieldFocusBridge, actions: Actions) {
            self.model = model
            self.bridge = bridge
            self.actions = actions
        }

        var body: some View {
            VStack {
                RecipientInputSection(
                    viewModel: model, focusedField: $focus, bodyFocusBridge: bridge,
                    recipientRowHeight: $rowHeight, showSubjectField: false, style: .iMessage,
                    autocompleteTopInset: 0, onContactButtonTapped: nil
                )
                ComposeInputBar(
                    viewModel: model, focusedField: $focus, bodyFocusBridge: bridge,
                    onSendSuccess: { actions.onSendSuccess() }, onCancel: { actions.cancels += 1 },
                    style: .iMessage
                )
            }
            .macDraftFileDropOverlay(acceptsFiles: { true }, onDropFiles: { _ in
                actions.fileDrops += 1
                return true
            })
        }
    }

    @MainActor
    private struct Harness {
        let model: ComposeViewModel
        let coordinator: MockOutboundMessageCoordinator
        let actions: Actions
        let host: MacOffscreenHost
        let field: MacReplyTextView

        func commandReturn(repeating: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: repeating, keyCode: 36
            ))
            XCTAssertTrue(host.window.performKeyEquivalent(with: event))
        }

        func recipientField() throws -> NSTextField {
            func editableField(in view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable { return field }
                for subview in view.subviews {
                    if let field = editableField(in: subview) { return field }
                }
                return nil
            }
            return try XCTUnwrap(editableField(in: host.hostingView))
        }
    }

    private func mount(recipient: Bool = true) throws -> Harness {
        let coordinator = MockOutboundMessageCoordinator()
        let model = makeMacComposeFieldModel(coordinator: coordinator)
        model.body = "Hello"
        if recipient { model.addRecipient(email: "friend@example.com") }
        let bridge = ReplyFieldFocusBridge()
        let actions = Actions()
        let host = MacOffscreenHost(
            window: try makeTestHostWindow(), size: CGSize(width: 500, height: 240),
            rootView: Fields(model: model, bridge: bridge, actions: actions)
        )
        addTeardownBlock { @MainActor in host.close() }
        let field = try XCTUnwrap(host.waitForView(MacReplyTextView.self))
        XCTAssertTrue(host.window.makeFirstResponder(field))
        field.setSelectedRange(NSRange(location: 5, length: 0))
        return Harness(model: model, coordinator: coordinator, actions: actions, host: host, field: field)
    }

    func testReturn_preservesTheDraftAndAppendsAtTheCaret() throws {
        for hasRecipient in [true, false] {
            let h = try mount(recipient: hasRecipient)
            for selector in [#selector(NSResponder.insertNewline(_:)),
                             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)),
                             #selector(NSResponder.insertLineBreak(_:))] {
                h.field.doCommand(by: selector)
            }
            XCTAssertEqual(h.field.selectedRange(), NSRange(location: 8, length: 0))
            h.field.insertText("again", replacementRange: h.field.selectedRange())
            h.host.settle()
            XCTAssertEqual(h.model.body, "Hello\n\n\nagain")
            XCTAssertEqual(h.coordinator.sendCount, 0)
        }
    }

    func testCommandReturn_sendsTheUndoneBodyExactlyOnce() throws {
        let h = try mount()
        h.field.insertText("X", replacementRange: NSRange(location: 0, length: 5))
        let undo = try XCTUnwrap(h.field.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(h.field.string, "Hello")
        XCTAssertEqual(h.model.body, "Hello")
        let sent = expectation(description: "Undo-restored body admitted")
        h.actions.onSendSuccess = { sent.fulfill() }
        try h.commandReturn()
        try h.commandReturn()
        wait(for: [sent], timeout: 5)
        guard case .compose(let request) = h.coordinator.lastRequest else {
            return XCTFail("Command-Return did not reach the outbound coordinator")
        }
        XCTAssertEqual(request.body, "Hello")
        XCTAssertEqual(h.coordinator.sendCount, 1)
    }

    func testCommandReturn_checksTheFieldAndRefusesRepeatOrMarkedText() throws {
        let h = try mount()
        try h.commandReturn(repeating: true)
        h.field.setMarkedText("語", selectedRange: NSRange(location: 1, length: 0),
                              replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(h.field.hasMarkedText())
        try h.commandReturn()
        h.host.settle()
        XCTAssertEqual(h.coordinator.sendCount, 0)

        h.field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertFalse(h.field.hasMarkedText())
        XCTAssertEqual(h.model.body, "Hello語")
        h.model.setAttachmentImportInProgress(true, id: UUID())
        try h.commandReturn()
        h.host.settle()
        XCTAssertEqual(h.coordinator.sendCount, 0)
    }

    func testEscapeOfferedOnceAndEditorDisabledWhileSending() throws {
        let h = try mount()
        h.field.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(h.actions.cancels, 1)
        h.model.isSending = true
        h.host.settle()
        XCTAssertFalse(h.field.isEditable)
        h.field.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try h.commandReturn()
        h.host.settle()
        XCTAssertEqual(h.actions.cancels, 1)
        XCTAssertEqual(h.coordinator.sendCount, 0)
    }

    func testTabAndBacktab_selectToAndItsReturnFocusesTheBody() throws {
        let h = try mount()
        let to = try h.recipientField()
        for selector in [#selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:))] {
            h.field.doCommand(by: selector)
            h.host.settle()
            let editor = try XCTUnwrap(to.currentEditor() as? NSTextView)
            XCTAssertTrue(h.host.window.firstResponder === editor)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            h.host.settle()
            XCTAssertTrue(h.host.window.firstResponder === h.field)
        }
        XCTAssertEqual(h.model.body, "Hello")
        XCTAssertEqual(h.coordinator.sendCount, 0)
    }

    func testCommandReturn_whileToHasFocus_sendsTheAddressRestoredByUndo() throws {
        let h = try mount(recipient: false)
        h.model.recipientInput = "first@example.com"
        h.host.settle()
        let to = try h.recipientField()
        XCTAssertTrue(h.host.window.makeFirstResponder(to))
        let editor = try XCTUnwrap(to.currentEditor() as? NSTextView)
        editor.insertText("second@example.com", replacementRange: NSRange(location: 0, length: 17))
        h.host.settle()
        XCTAssertEqual(h.model.recipientInput, "second@example.com")
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(editor.string, "first@example.com")
        XCTAssertEqual(h.model.recipientInput, "first@example.com")
        undo.redo()
        XCTAssertEqual(h.model.recipientInput, "second@example.com")
        undo.undo()
        XCTAssertEqual(h.model.recipientInput, "first@example.com")
        let sent = expectation(description: "Undo-restored recipient admitted")
        h.actions.onSendSuccess = { sent.fulfill() }
        try h.commandReturn()
        wait(for: [sent], timeout: 5)
        guard case .compose(let request) = h.coordinator.lastRequest else {
            return XCTFail("Command-Return with To focused did not reach the outbound coordinator")
        }
        XCTAssertEqual(request.recipientEmails, ["first@example.com"])
        XCTAssertEqual(h.coordinator.sendCount, 1)
    }

    func testCommandReturn_leavesMarkedRecipientUnsent() throws {
        let h = try mount()
        let to = try h.recipientField()
        XCTAssertTrue(h.host.window.makeFirstResponder(to))
        let editor = try XCTUnwrap(to.currentEditor() as? NSTextView)
        editor.setMarkedText("new", selectedRange: NSRange(location: 3, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        try h.commandReturn()
        h.host.settle()
        XCTAssertEqual(h.coordinator.sendCount, 0)
    }

    func testCommandReturn_immediatelyAfterAutocomplete_keepsOnlyTheChosenRecipient() throws {
        let h = try mount(recipient: false)
        let to = try h.recipientField()
        XCTAssertTrue(h.host.window.makeFirstResponder(to))
        let editor = try XCTUnwrap(to.currentEditor() as? NSTextView)
        editor.insertText("friend@example.co", replacementRange: editor.selectedRange())
        h.host.settle()

        let contact = CNMutableContact()
        contact.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: "friend@example.com" as NSString)]
        let suggestion = ContactSuggestion(cardIdentifier: contact.identifier, displayName: "friend@example.com", email: "friend@example.com", imageData: nil)
        h.model.autocompleteService.autocompleteContacts = [suggestion]
        h.model.selectContact(suggestion)
        // A shortcut can arrive before the field redraws with the prefix cleared.
        let sent = expectation(description: "Chosen recipient admitted")
        h.actions.onSendSuccess = { sent.fulfill() }
        try h.commandReturn()
        wait(for: [sent], timeout: 5)
        guard case .compose(let request) = h.coordinator.lastRequest else { return XCTFail("Expected a compose send") }
        XCTAssertEqual(request.recipientEmails, ["friend@example.com"])
    }

    func testPaste_keepsTextAndRefusesFilesAndPictures() throws {
        let h = try mount()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        h.field.pasteboardForPaste = { pasteboard }
        var refusals = 0
        h.field.refusePaste = { refusals += 1 }
        pasteboard.setString("Plain words", forType: .string)
        XCTAssertFalse(h.field.answerPaste())
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(fileURLWithPath: "/example.pdf") as NSURL])
        XCTAssertTrue(h.field.answerPaste())
        pasteboard.clearContents()
        pasteboard.setData(Data([1]), forType: .png)
        XCTAssertTrue(h.field.answerPaste())
        XCTAssertEqual(refusals, 2)
        XCTAssertEqual(h.actions.fileDrops, 0)
        XCTAssertEqual(h.model.body, "Hello")
        XCTAssertTrue(h.model.attachments.isEmpty)
    }
}
#endif
