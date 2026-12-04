import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct NewsletterPreviewCard: View {
    let model: NewsletterPreviewModel
    @Environment(\.emailPreviewCardMetrics) private var metrics

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let heroImageURL = model.heroImageURL {
                NewsletterPreviewHeroImage(
                    imageURL: heroImageURL,
                    displayMode: model.heroImageDisplayMode
                )
                    .frame(height: 142)
                    .clipped()
            }

            VStack(alignment: .leading, spacing: 10) {
                header

                Text(model.title)
                    .font(metrics.font(\.titleSize, .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(model.heroImageURL == nil ? 3 : 2)

                if let subtitle = model.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(metrics.font(\.detailSize, .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Text(model.snippet)
                    .font(metrics.font(\.subtitleSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(model.heroImageURL == nil ? 4 : 3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(metrics.cardPadding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .emailPreviewCardChrome()
    }

    @ViewBuilder
    private var header: some View {
        if let sourceLine = sourceLine {
            HStack(spacing: 8) {
                Text(sourceLine)
                    .font(metrics.font(\.labelSize, .semibold))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)

                if let sourceDomain = model.sourceDomain, sourceDomain != sourceLine {
                    Text(sourceDomain)
                        .font(metrics.font(\.labelSize, .medium))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var sourceLine: String? {
        if let sourceLabel = model.sourceLabel, !sourceLabel.isEmpty {
            return sourceLabel
        }

        if let sourceDomain = model.sourceDomain, !sourceDomain.isEmpty {
            return sourceDomain
        }

        return nil
    }
}

private struct NewsletterPreviewHeroImage: View {
    let imageURL: String
    let displayMode: NewsletterPreviewHeroImageDisplayMode

    @State private var loadedImage: PlatformImage?
    @State private var isLoading = false
    @State private var activeImageURL: String?

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color.accentColor.opacity(0.18),
                    Color.primary.opacity(0.08)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            if let loadedImage {
                heroImageView(for: loadedImage)
                    .transition(.opacity)
            } else if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
            } else {
                Image(systemName: "newspaper.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: imageURL) {
            await loadImage(for: imageURL)
        }
    }

    @ViewBuilder
    private func heroImageView(for image: PlatformImage) -> some View {
        switch NewsletterPreviewHeroImageDisplayMode.resolved(
            preferred: displayMode,
            imageSize: image.size
        ) {
        case .fill:
            Image(platformImage: image)
                .resizable()
                .scaledToFill()
        case .fit:
            VStack(spacing: 0) {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)

                Spacer(minLength: 0)
            }
        }
    }

    private func loadImage(for requestedURL: String) async {
        await MainActor.run {
            activeImageURL = requestedURL
            loadedImage = nil
            isLoading = true
        }

        let image = await EmailPreviewCardImageLoader.loadImageReasking {
            await EmailPreviewCardImageLoader.loadImage(from: requestedURL)
        } onFirstMiss: {
            await MainActor.run { if activeImageURL == requestedURL { isLoading = false } }
        }
        guard !Task.isCancelled else {
            return
        }

        await MainActor.run {
            guard activeImageURL == requestedURL else {
                return
            }
            loadedImage = image.flatMap { loaded in
                guard loaded.size.width > 1, loaded.size.height > 1 else {
                    return nil
                }
                return loaded
            }
            isLoading = false
        }
    }
}
