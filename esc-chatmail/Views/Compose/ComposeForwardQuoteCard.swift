import SwiftUI

/// The forwarded message in the Forward sheet: who sent it, then the original note.
/// A long or HTML-only original scrolls in the card (`ComposeForwardQuote.showsOriginalHTML`).
struct ComposeForwardQuoteCard: View {
    let quote: ComposeForwardQuote
    /// Whether `quote.bodyText` is the original's own text. See `showsOriginalHTML`.
    let plainBodyIsComplete: Bool?
    let preview: ForwardedPreviewState
    let inlineResources: [CIDSchemeHandler.LocalResource]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if quote.senderName != nil || quote.timestampText != nil {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    if let senderName = quote.senderName {
                        Text(senderName)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if let timestampText = quote.timestampText {
                        Text(timestampText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            if let subject = quote.subject, !subject.isEmpty {
                Text(subject)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
            }

            if let recipientLine = quote.recipientLine {
                Text("To: \(recipientLine)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if let ccLine = quote.ccLine {
                Text("Cc: \(ccLine)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            messageBody
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondarySystemBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrowshape.turn.up.right.fill")
                .font(.system(size: 10, weight: .semibold))

            Text("Forwarded message")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
    }

    private var showsWebPreview: Bool {
        if case .plainText = preview { return false }
        return ComposeForwardQuote.showsOriginalHTML(
            bodyText: quote.bodyText,
            plainBodyIsComplete: plainBodyIsComplete
        )
    }

    @ViewBuilder
    private var messageBody: some View {
        if showsWebPreview {
            switch preview {
            case .html(let previewHTML, let previewIsDarkMode):
                // The appearance the HTML was built for, not the environment's: at a change
                // of appearance the old HTML stays until the new one is built off the main
                // actor, and given the new appearance meanwhile WebKit would reload it on
                // the wrong background, then again (`ForwardedPreviewState.html`). An email that
                // sets its own colors is built on a light page for a dark app too
                // (`HTMLPreviewPage`).
                BaseEmailWebView(
                    htmlContent: previewHTML,
                    mode: .scrollingSimplePreview,
                    isDarkMode: HTMLPreviewPage.isDark(previewHTML, inDarkMode: previewIsDarkMode),
                    inlineResources: inlineResources
                )
                .frame(height: ComposeForwardQuote.htmlBodyHeight)
            case .preparing:
                ProgressView()
                    .accessibilityLabel("Loading the forwarded message")
                    .frame(maxWidth: .infinity)
                    .frame(height: ComposeForwardQuote.htmlBodyHeight)
            case .plainText:
                scrollingPlainBody
            }
        } else if ComposeForwardQuote.scrollsPlainBody(quote.bodyText) {
            scrollingPlainBody
        } else {
            plainBody
        }
    }

    /// A long original with no stored HTML, held to the same height as the web view.
    private var scrollingPlainBody: some View {
        ScrollView {
            Text(quote.bodyText)
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: ComposeForwardQuote.htmlBodyHeight)
    }

    @ViewBuilder
    private var plainBody: some View {
        if !quote.bodyText.isEmpty {
            Text(quote.bodyText)
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
