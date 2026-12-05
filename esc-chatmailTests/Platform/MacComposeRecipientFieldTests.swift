#if os(macOS)
import AppKit
import Contacts
import SwiftUI
import XCTest
@testable import esc_chatmail

@MainActor
final class MacComposeRecipientFieldTests: XCTestCase {
    private enum FocusExit: CaseIterable {
        case tab, otherField, noResponder
    }

    /// An offscreen window ordinarily consumes a first click to activate itself. Let AppKit
    /// deliver it to the SwiftUI suggestion button without showing or activating the host.
    private final class InputWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private struct Fields: View {
        @ObservedObject var model: ComposeViewModel
        @FocusState private var focus: ComposeView.FocusField?
        @State private var rowHeight: CGFloat = 0
        @State private var subject = "Next field"

        init(model: ComposeViewModel) {
            self.model = model
        }

        var body: some View {
            let section = RecipientInputSection(
                viewModel: model,
                focusedField: $focus,
                bodyFocusBridge: ReplyFieldFocusBridge(),
                recipientRowHeight: $rowHeight,
                showSubjectField: true,
                style: .standard,
                autocompleteTopInset: 0,
                onContactButtonTapped: nil
            )
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    section.body
                    TextField("Subject", text: $subject)
                        .focused($focus, equals: .subject)
                    Spacer()
                }
                section.autocompleteOverlay
            }
        }
    }

    // Revert-check: removing the focus change handler leaves the address in the field.
    func testRecipientField_tabFieldMoveOrNilResponder_commitsTypedAddress() throws {
        for exit in FocusExit.allCases {
            let (host, model) = try mount()
            defer { host.close() }
            try enter("friend@example.com", in: host)
            XCTAssertEqual(model.recipientInput, "friend@example.com", "\(exit)")
            XCTAssertTrue(model.recipients.isEmpty, "\(exit)")

            switch exit {
            case .tab:
                let tab = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.window.windowNumber,
                    context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
                ))
                host.window.sendEvent(tab)
            case .otherField:
                let subject = try XCTUnwrap(editableFields(in: host.hostingView).first { $0.stringValue == "Next field" })
                XCTAssertTrue(host.window.makeFirstResponder(subject))
            case .noResponder:
                XCTAssertTrue(host.window.makeFirstResponder(nil))
            }
            host.settle()

            XCTAssertEqual(model.recipients.map(\.email), ["friend@example.com"], "\(exit)")
            XCTAssertEqual(model.recipientInput, "", "\(exit)")
        }
    }

    /// Revert-check: committing the typed prefix in the suggestion button's action adds two recipients.
    func testRecipientField_suggestionClickAfterTypedPrefix_addsOnlyTheSuggestion() async throws {
        let (host, model) = try mount()
        defer { host.close() }
        // SwiftUI only tracks the button's mouse sequence in an ordered window. The host's
        // frame stays far offscreen, and ordering it at the back does not activate the app.
        host.window.orderBack(nil)
        try enter("bob@example.co", in: host)
        XCTAssertEqual(model.recipientInput, "bob@example.co")
        XCTAssertTrue(model.recipients.isEmpty)

        model.autocompleteService.searchContacts(query: "bob@example.co")
        await model.autocompleteService.pendingSearch?.value
        XCTAssertEqual(model.autocompleteService.autocompleteContacts.map(\.email), ["bob@example.com"])
        XCTAssertTrue(model.autocompleteService.showAutocomplete)
        host.settle()

        // The overlay anchors its first row directly below To. Use the center of the row's
        // contents (40 pt at the default size, with 12 pt padding) in window coordinates.
        let toField = try XCTUnwrap(editableFields(in: host.hostingView).first { $0.currentEditor() != nil })
        let centerOfTo = toField.convert(toField.bounds, to: nil).midY
        let point = NSPoint(x: host.hostingView.bounds.midX, y: centerOfTo - 22 - 32)
        host.window.sendEvent(try host.mouse(.leftMouseDown, at: point))
        host.window.sendEvent(try host.mouse(.leftMouseUp, at: point))
        host.settle()

        XCTAssertEqual(model.recipients.map(\.email), ["bob@example.com"])
        XCTAssertEqual(model.recipientInput, "")
    }

    private func mount() throws -> (MacOffscreenHost, ComposeViewModel) {
        let model = makeMacComposeFieldModel(coordinator: MockOutboundMessageCoordinator())
        let host = MacOffscreenHost(
            window: try makeTestHostWindow(InputWindow.self),
            size: CGSize(width: 500, height: 300),
            rootView: Fields(model: model)
        )
        host.settle()
        return (host, model)
    }

    private func enter(_ text: String, in host: MacOffscreenHost) throws {
        let field = try XCTUnwrap(editableFields(in: host.hostingView).first { $0.stringValue.isEmpty })
        XCTAssertTrue(host.window.makeFirstResponder(field))
        host.settle()
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
        host.settle()
    }

    private func editableFields(in view: NSView) -> [NSTextField] {
        if let field = view as? NSTextField, field.isEditable { return [field] }
        return view.subviews.flatMap { editableFields(in: $0) }
    }
}

/// A recording send coordinator and authorized synthetic Contacts store for both
/// production compose field suites. No test requests or searches the user's contacts.
@MainActor
func makeMacComposeFieldModel(coordinator: MockOutboundMessageCoordinator) -> ComposeViewModel {
    let stack = CoreDataStack(persistentContainerForTesting: TestCoreDataStack().persistentContainer)
    let base = Dependencies(
        coreDataStack: stack,
        keychainService: MockKeychainService(),
        outboundMessageCoordinator: coordinator
    ).makeComposeDependencies()
    let cards = [("Bob", "bob@example.com"), ("Friend", "friend@example.com")].map { name, email in
        let contact = CNMutableContact()
        contact.givenName = name
        contact.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: email as NSString)]
        return contact
    }
    let contacts = ContactsResolver(authorizationStatusProvider: { .authorized }, contactReader: CountingContactStore(contacts: cards), notificationCenter: NotificationCenter())
    return ComposeViewModel(dependencies: ComposeDependencies(
        storage: base.storage,
        messaging: base.messaging,
        makeRecipientManager: base.makeRecipientManager,
        makeContactAutocompleteService: { ContactAutocompleteService(resolver: contacts) },
        makeComposeAttachmentManager: base.makeComposeAttachmentManager,
        currentAccountEmail: { nil }
    ))
}
#endif
