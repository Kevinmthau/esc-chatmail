#if os(iOS)
import XCTest
import Contacts
@testable import esc_chatmail

final class ComposeContactPickerTests: XCTestCase {
    func testComposePicker_installsEmailSelectionPredicates() throws {
        let source = try repositorySource("esc-chatmail/Views/Compose/ComposeContactPicker.swift")
        XCTAssertTrue(source.contains("picker.predicateForEnablingContact = ComposeContactPickerPolicy.enabled"))
        XCTAssertTrue(source.contains("picker.predicateForSelectionOfContact = ComposeContactPickerPolicy.selectContact"))
        XCTAssertTrue(source.contains("picker.predicateForSelectionOfProperty = ComposeContactPickerPolicy.selectProperty"))
        XCTAssertTrue(source.contains("onSelection(address, ComposeContactPickerPolicy.name(on: contactProperty.contact))"))
    }

    func testPickerPredicates_disablePhoneOnlyAndSelectSingleUsableAddress() {
        let card = CNMutableContact()
        card.phoneNumbers = [CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: "5550100"))]
        XCTAssertFalse(ComposeContactPickerPolicy.enabled.evaluate(with: card))
        card.emailAddresses = [CNLabeledValue(label: nil, value: "bad" as NSString),
                               CNLabeledValue(label: nil, value: "First@Example.com" as NSString)]
        XCTAssertTrue(ComposeContactPickerPolicy.enabled.evaluate(with: card))
        XCTAssertTrue(ComposeContactPickerPolicy.selectContact.evaluate(with: card))
        XCTAssertEqual(ComposeContactPickerPolicy.address(on: card), "First@Example.com")
        card.emailAddresses.append(CNLabeledValue(label: nil, value: "second@example.com" as NSString))
        XCTAssertFalse(ComposeContactPickerPolicy.selectContact.evaluate(with: card))
    }
}
#endif
