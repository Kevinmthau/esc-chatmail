#if os(iOS)
import SwiftUI
import XCTest
@testable import esc_chatmail

/// The canary for `HostedAccessibility`: with the test host's accessibility runtime switched on,
/// SwiftUI builds elements for a mounted view. If a simulator runtime moves or drops the private
/// switch, or SwiftUI stops building elements under it, this fails, rather than every test
/// written on the helper reading an empty tree.
@MainActor
final class HostedAccessibilityRuntimeTests: XCTestCase {
    /// Revert-check: deleting the `enableHostedAccessibility()` call fails this (no element)
    /// when the suite runs alone: the runtime stays on for the rest of the process, so after
    /// another hosted accessibility test in the same run the mutation passes.
    func testRuntimeOn_aMountedButton_isOneNamedButtonElementThatActivatesOnce() async throws {
        try enableHostedAccessibility()
        var presses = 0
        let host = try mountInTestWindow(
            Button("Canary") { presses += 1 }
                .padding()
        )

        let elements = await hostedAccessibilityElements(in: host.view) { elements in
            elements.contains { $0.label == "Canary" }
        }
        let button = try XCTUnwrap(elements.first { $0.label == "Canary" })

        XCTAssertTrue(button.traits.contains(.button), button.description)
        XCTAssertTrue(button.activate())
        XCTAssertEqual(presses, 1)
    }

    /// The helper sees custom actions above an element: on its accessibility container, and on
    /// the container's superviews. A row's test asks for there to be none
    /// (`ConversationListAccessibilityHostedTests`); on iOS 27.0 there are none, so only this
    /// shows that the assertion could fail.
    ///
    /// Revert-check: returning `[]` from `HostedAccessibilityElement.ancestorCustomActionNames`
    /// fails this.
    func testAncestorCustomActionNames_readsTheContainerChainAndItsSuperviews() {
        let cell = UIView()
        cell.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Archive") { _ in true }]
        let content = UIView()
        cell.addSubview(content)
        content.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Report Spam") { _ in true }]
        let row = UIAccessibilityElement(accessibilityContainer: content)
        row.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Read") { _ in true }]

        let element = HostedAccessibilityElement(object: row)

        XCTAssertEqual(element.customActionNames, ["Read"])
        XCTAssertEqual(element.ancestorCustomActionNames, ["Report Spam", "Archive"], element.descriptionWithAncestry)
    }
}
#endif
