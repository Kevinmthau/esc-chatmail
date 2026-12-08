import Foundation
import XCTest

/// Raw RFC 822 fixtures (`TestSupport/Fixtures/EML/*.eml`), copied into the test bundle.
///
/// To add a regression fixture from a device: Developer Tools → Export Original (.eml) on the
/// message, then drop the file into `TestSupport/Fixtures/EML/` with a unique name (the bundle
/// is flat). `MessageDebugEMLFixtureTests` replays every fixture there with no further code;
/// add a named test beside it for what that message should do. `.gitattributes` keeps the
/// files' bytes (CRLF, 8-bit) exactly as exported. Mind what a fixture holds: it is the whole
/// email, so replace personal content before committing one.
enum EMLFixtures {
    private final class BundleToken {}

    static var bundle: Bundle { Bundle(for: BundleToken.self) }

    static func data(named name: String, file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        let url = try XCTUnwrap(
            bundle.url(forResource: name, withExtension: "eml"),
            "\(name).eml is not in the test bundle",
            file: file,
            line: line
        )
        return try Data(contentsOf: url)
    }

    /// Every `.eml` in the bundle, sorted by name.
    static func allURLs() -> [URL] {
        (bundle.urls(forResourcesWithExtension: "eml", subdirectory: nil) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
