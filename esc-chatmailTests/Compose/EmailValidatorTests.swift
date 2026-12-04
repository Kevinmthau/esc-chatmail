import XCTest
@testable import esc_chatmail

final class EmailValidatorTests: XCTestCase {
    private let valid = [
        "o'brien@example.com", "a&b@example.com", "a=b@example.com",
        "!#$%&'*+/=?^_`{|}~-@example.com", "A.B@Sub-Domain.Example",
        "first.last+label@gmail.com", "a_b@example.com", "a@x.co"
    ]
    private let invalid = [
        ".a@example.com", "a.@example.com", "a..b@example.com",
        "a@-b.com", "a@b-.com", "a@b..com", "a@b.c",
        "a@b", "a@" + String(repeating: "x", count: 64) + ".com", "a@@b.com"
    ]

    /// Revert-check: the dot-atom in EmailValidator's whole-address grammar.
    func testIsValid_dotAtomPunctuation_isTrue() {
        for address in valid { XCTAssertTrue(EmailValidator.isValid(address), address) }
    }

    /// Revert-check: the label and dot-atom boundaries in EmailValidator's pattern.
    func testIsValid_addressTheReaderCannotReadBack_isFalse() {
        for address in invalid { XCTAssertFalse(EmailValidator.isValid(address), address) }
        XCTAssertFalse(EmailValidator.isValid("a@b.com\n"))
    }

    /// Revert-check: use the old independent validator pattern.
    func testIsValid_everyTableAddress_agreesWithTheEchoReader() throws {
        for address in valid + invalid {
            let mime = MimeBuilder.buildSimpleMessage(
                to: [address], from: "sender@example.com", fromName: nil, body: "Hello",
                subject: nil, inReplyTo: nil, references: []
            )
            let header = try XCTUnwrap(String(decoding: mime, as: UTF8.self)
                .components(separatedBy: "\r\n").first { $0.hasPrefix("To: ") })
            let echo = EmailAddressListParser.mailboxes(from: String(header.dropFirst(4))).map(\.email)
            XCTAssertEqual(EmailValidator.isValid(address), echo == [EmailNormalizer.normalize(address)], address)
        }
    }

    /// HONEST SCOPE: these spellings remain gated pending a synthetic Gmail outbound-and-echo test.
    func testIsValid_unverifiedInternationalizedAddresses_areRefused() {
        for address in ["δοκιμή@example.com", "a@bücher.example", "a@example.xn--p1ai",
                        "ſ@example.com", "a@K.example"] {
            XCTAssertFalse(EmailValidator.isValid(address), address)
        }
    }
}
