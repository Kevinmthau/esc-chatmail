import Foundation

/// Canonical implementation of the HTML cleanup degradation chain: try each
/// removal mode in order and keep the first output that still has meaningful
/// content, falling back to the original HTML when every mode wipes it.
///
/// Previously three verbatim copies: `ChatBubbleTextProcessor
/// .cleanedHTMLForProcessing`, `HTMLContentLoader.prepareHTMLForDisplay`, and
/// `MessageBubbleHTMLAnalysisBuilder.cleanedHTMLForAttachmentFiltering`.
enum HTMLCleanupFallback {
    struct Result: Equatable {
        /// The first cleanup output that retained meaningful content, or the
        /// original HTML when no mode did.
        let html: String
        /// The mode that produced `html`; nil when every attempt wiped the
        /// content and the original HTML was returned.
        let appliedMode: HTMLQuoteRemover.RemovalMode?
        /// Whether a firm's template was taken from `html` (`FirmTemplateSignature`): no pass over
        /// its text looks for a signature then.
        let tookFirmTemplate: Bool
    }

    /// - Parameter sender: who sent the message, handed to every mode's cleanup.
    static func cleanedHTML(
        from html: String,
        modes: [HTMLQuoteRemover.RemovalMode],
        sender: SignatureSender
    ) -> Result {
        // `hasMeaningfulContent` is a pure function of its input, so a mode
        // whose output is byte-identical to one already judged non-meaningful
        // (quoted-only often equals quoted-and-signatures when no signature
        // was found) cannot come out differently; skip the repeat check.
        var rejectedOutputs: [String] = []
        for mode in modes {
            // A message that is only a signature loses all of it to the sender's evidence, and the
            // next mode then kept the whole of it, where the line shapes alone had left the name.
            // So a mode the sender emptied is asked again without one before it is given up.
            let senders = sender.isUnknown || mode != .quotedAndSignatures ? [sender] : [sender, SignatureSender.unknown]
            for sender in senders {
                var tookFirmTemplate = false
                let cleaned = HTMLQuoteRemover.removeQuotes(
                    from: html, mode: mode, sender: sender, onFirmTemplate: { tookFirmTemplate = true }
                ) ?? html
                if rejectedOutputs.contains(where: { $0.utf8.elementsEqual(cleaned.utf8) }) {
                    continue
                }
                if HTMLMeaningfulContentChecker.hasMeaningfulContent(cleaned) {
                    return Result(html: cleaned, appliedMode: mode, tookFirmTemplate: tookFirmTemplate)
                }
                rejectedOutputs.append(cleaned)
            }
        }

        return Result(html: html, appliedMode: nil, tookFirmTemplate: false)
    }
}
