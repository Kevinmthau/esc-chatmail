import SwiftUI

/// The card of a web page shared through Safari's Share ▸ Mail (`SharedLinkPreviewModel`):
/// the sender's note, if they wrote one, then the page's picture, title, opening lines and
/// site, as a messaging app draws a shared link. Sizes come from `EmailPreviewCardMetrics`;
/// the picture is the newsletter card's hero view and loads through the same gate.
struct SharedLinkPreviewCard: View {
    let model: SharedLinkPreviewModel
    @Environment(\.emailPreviewCardMetrics) private var metrics

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let note = model.note {
                Text(note)
                    .font(metrics.font(\.subtitleSize))
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(metrics.cardPadding)

                Divider()
            }

            if let imageURL = model.imageURL {
                NewsletterPreviewHeroImage(
                    imageURL: imageURL,
                    displayMode: .fill,
                    placeholderSystemImage: "link",
                    fillAlignment: .top
                )
                .frame(height: 142)
                .frame(maxWidth: .infinity)
                .clipped()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(model.title)
                    .font(metrics.font(\.titleSize, .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(model.imageURL == nil ? 3 : 2)
                    .fixedSize(horizontal: false, vertical: true)

                if let excerpt = model.excerpt {
                    Text(excerpt)
                        .font(metrics.font(\.subtitleSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(model.imageURL == nil ? 3 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 4) {
                    Image(systemName: "link")
                        .font(metrics.font(\.labelSize, .semibold))
                    Text(model.sourceLabel)
                        .font(metrics.font(\.labelSize, .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            }
            .padding(metrics.cardPadding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .emailPreviewCardChrome()
    }

    /// What VoiceOver says for the card: the sender's note, then the link's title and site.
    static func accessibilityLabel(for model: SharedLinkPreviewModel) -> String {
        let link = "Shared link: \(model.title), \(model.sourceLabel)"
        guard let note = model.note else { return link }
        return "\(note). \(link)"
    }
}
