import XCTest
@testable import esc_chatmail

/// Tests for GoogleConfig configuration validation.
final class GoogleConfigTests: XCTestCase {

    // MARK: - Configuration Values Tests

    func testAdditionalScopes_areGmailModify() {
        XCTAssertEqual(GoogleConfig.additionalScopes, ["https://www.googleapis.com/auth/gmail.modify"],
                       "Should include gmail.modify scope for full email access")
    }

    // MARK: - Configuration Error Tests

    func testConfigurationError_providesDescriptiveMessage() {
        let error = GoogleConfig.ConfigurationError.missingKey("TEST_KEY")
        let description = error.errorDescription ?? ""

        XCTAssertTrue(description.contains("TEST_KEY"),
                     "Error message should include the missing key name")
        XCTAssertTrue(description.contains("xcconfig"),
                     "Error message should mention xcconfig files")
        XCTAssertTrue(description.contains("Config.xcconfig.template"),
                     "Error message should reference the template file")
    }
}
