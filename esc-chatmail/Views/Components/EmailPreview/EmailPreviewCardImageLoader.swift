#if canImport(UIKit)
import UIKit
#endif

/// Shared load path for remote images shown on native preview cards.
/// Every card image fetch goes through the auto-load gate here so the
/// remote-image policy cannot drift between card views.
enum EmailPreviewCardImageLoader {
    static func loadImageReasking(
        using load: () async -> PlatformImage?,
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0 * 1_000_000_000) },
        onFirstMiss: () async -> Void
    ) async -> PlatformImage? {
        if let image = await load() { return image }
        guard !Task.isCancelled else { return nil }
        await onFirstMiss()
        for seconds: UInt64 in [30, 60, 120] {
            do { try await sleep(seconds) } catch { return nil }
            guard !Task.isCancelled else { return nil }
            if let image = await load() { return image }
        }
        return nil
    }

    static func loadImage(from rawURL: String) async -> PlatformImage? {
        guard let autoLoadableURL = EmailPreviewRemoteImageURL.autoLoadableNativePreviewURL(rawURL) else {
            return nil
        }

        return await EnhancedImageCache.shared.loadImage(from: autoLoadableURL)
    }
}
