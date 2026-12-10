import Foundation

/// Whether a message's chat preview gets a line break put before a closing
/// phrase at its end (`TextProcessing.formatSignOffLineBreaks`).
///
/// Why: that formatting is for mail a sender's client flattened onto one line
/// ("…for your help. Regards, Kevin"). The user's own replies are shown as they
/// typed them: the optimistic row's preview is the composer's trimmed text, and
/// when sync stored Gmail's copy with the break added ("…to coordinate? Thank
/// you!" became "…to coordinate?" + a blank line + "Thank you!"), the bubble
/// grew a line as the echo replaced the optimistic row, one of the jumps after
/// every reply that ended in a closing phrase (2026-12 screen recording), and
/// the reply kept a break the user never typed.
///
/// Ingest only: the received-row repair (`ChatPreviewRepair`'s
/// `receivedHTMLRederivation`) never derives an own row, and own rows'
/// rich-content pre-run is skipped (`richContentPrerunApplies`), so no
/// classifier input changes and neither `chatPreviewDerivationVersion` nor
/// `richContentVerdictEpoch` moves. An own row stored before this keeps its
/// break until it is fetched again.
enum OwnTextSignOffPolicy {
    static func formatsSignOffLineBreaks(isFromMe: Bool) -> Bool {
        !isFromMe
    }
}
