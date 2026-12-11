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

/// A card's remote picture over a tinted ground, loaded through `EmailPreviewCardImageLoader`:
/// the newsletter card's hero, and the shared-link card's page picture.
struct NewsletterPreviewHeroImage: View {
    let imageURL: String
    let displayMode: NewsletterPreviewHeroImageDisplayMode
    /// Drawn while there is no picture and none is loading.
    let placeholderSystemImage: String
    /// Which part of a filled picture stays in view. The shared-link card keeps the top: a
    /// news photo is mostly portrait, and its middle third cut a person off at the neck.
    let fillAlignment: Alignment

    @State private var loadedImage: PlatformImage?
    @State private var isLoading = false
    @State private var activeImageURL: String?

    /// Declared, not memberwise: under CI's Swift 6.3 the private state's initial values make
    /// the memberwise initializer private, and the shared-link card builds this in another
    /// file.
    init(
        imageURL: String,
        displayMode: NewsletterPreviewHeroImageDisplayMode,
        placeholderSystemImage: String = "newspaper.fill",
        fillAlignment: Alignment = .center
    ) {
        self.imageURL = imageURL
        self.displayMode = displayMode
        self.placeholderSystemImage = placeholderSystemImage
        self.fillAlignment = fillAlignment
    }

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
                Image(systemName: placeholderSystemImage)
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
                // The zero minimums keep the frame at the card's size: with none, a frame
                // takes a child taller than its proposal whole, and the picture centered.
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: fillAlignment)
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
