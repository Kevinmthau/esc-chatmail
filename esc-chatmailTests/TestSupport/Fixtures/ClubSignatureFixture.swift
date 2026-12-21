import Foundation

/// Anonymized reproduction of a club's Outlook reply whose signature stayed in the bubble
/// (debug package 2026-12-20). Names, numbers, hosts and dates are invented; the shapes are
/// preserved: "Best regards," and a first name typed by the author, then the club's signature
/// in a `<div>` of its own (a bold promotion, the club's name over its address and phone, its
/// email address, and its site with the club's 111 × 72 crest after a line break), then
/// Outlook's gray header and the forwarded reservation the author had sent.
///
/// The HTML and the cleaned text are read from the golden corpus, as
/// `QualifiedMobileSignatureFixture` reads its case, so the analysis and repair tests pin the
/// same input the corpus replay does. Only the leaked text, which the corpus does not record,
/// lives here.
enum ClubSignatureFixture {
    static let crestCaseID = "html_club_signature_crest_in_site_paragraph_removed"
    /// The same message with a photo declared at 640 × 427 in the crest's place.
    static let photoCaseID = "html_photo_in_club_signature_site_paragraph_kept"
    /// The Content-ID both cases' image is referenced by.
    static let imageContentID = "image001.png@01DD9A20.5B7C3D10"

    static func html(caseID: String = crestCaseID) throws -> String {
        try corpusCase(caseID).inputHTML
    }

    static func expectedChatText(caseID: String = crestCaseID) throws -> String {
        try corpusCase(caseID).expected
    }

    /// What the bubble showed before the fix: the whole signature below the name.
    static func leakedChatText() throws -> String {
        try expectedChatText() +
            "\n\nPromotion: Tuesday through Thursday, starting 8pm court rental is 25% Off." +
            "\n\nThe Harbor Club of Springfield 12 Elm Street\n\nSpringfield, IL 62701 217.555.0100 ext. 210" +
            "\n\nCourts@example.org\n\nwww.Example.org"
    }

    private struct Corpus: Decodable {
        let htmlToBubbleTextCases: [Case]
    }

    private struct Case: Decodable {
        let id: String
        let inputHTML: String
        let expected: String
    }

    private final class BundleToken {}

    private static func corpusCase(_ id: String) throws -> Case {
        // The bundled resource, not `#filePath`, as in `GoldenCorpusReplayTests.loadCorpus`:
        // the source path is unreadable from the simulator's test process.
        guard let url = Bundle(for: BundleToken.self).url(forResource: "golden_message_corpus", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
        guard let scenario = corpus.htmlToBubbleTextCases.first(where: { $0.id == id }) else {
            throw CocoaError(.coderValueNotFound)
        }
        return scenario
    }
}
