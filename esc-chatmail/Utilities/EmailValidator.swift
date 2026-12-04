import Foundation

enum EmailValidator {
    // Match the whole field, using only the ASCII spellings we can send and read back.
    private static let regex = try? NSRegularExpression(pattern: #"\A(?:\#(EmailNormalizer.bareAddressPattern))\z"#)

    static func isValid(_ email: String) -> Bool {
        regex?.firstMatch(in: email, range: NSRange(email.startIndex..., in: email)) != nil
    }
}
