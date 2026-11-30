import XCTest
import Combine
import UniformTypeIdentifiers
@testable import esc_chatmail

/// A memory warning's purge of the attachment caches reaches the loaders: one whose view has gone
/// lets its decoded image go and loads it again when shown, one a view shows keeps it. And the
/// preview a downsample falls back to is decoded to its target, not whole (architecture review
/// 2026-11, caching-memory#1, phase 2).
@MainActor
final class AttachmentThumbnailLoaderMemoryWarningTests: XCTestCase {
    private static let attachmentId = "local_memory-warning-loader-test"
    private static let localPath = "Attachments/memory-warning-loader-test.mov"
    private static let targetSize = CGSize(width: 100, height: 60)

    /// Lock-guarded because the frame operation runs off the main actor.
    private final class LoadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.withLock { _count } }
        func increment() { lock.withLock { _count += 1 } }
    }

    private nonisolated static func makeFrame() -> PlatformImage? {
        guard let context = CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = context.makeImage() else { return nil }
        return PlatformImage(cgImage: cgImage)
    }

    private func makeLoader(center: NotificationCenter, loads: LoadCounter) -> AttachmentThumbnailLoader {
        AttachmentThumbnailLoader(
            memoryWarningPurgeCenter: center,
            loadVideoThumbnailOperation: { _, _, _, _ in
                loads.increment()
                return Self.makeFrame()
            }
        )
    }

    private func showFrame(in loader: AttachmentThumbnailLoader) {
        loader.loadVideoThumbnail(
            attachmentId: Self.attachmentId,
            localPath: Self.localPath,
            targetSize: Self.targetSize
        )
    }

    /// Posts the purge and returns once the main queue has run every block the post enqueued: the
    /// marker's own block enqueues the fulfilment behind them, whatever order the center called its
    /// observers in.
    private func postPurgeAndDrainTheMainQueue(on center: NotificationCenter) async {
        let delivered = expectation(description: "the purge reached the main queue")
        let marker = center.publisher(for: AttachmentCacheActor.memoryWarningPurgeNotification)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                DispatchQueue.main.async { delivered.fulfill() }
            }
        center.post(name: AttachmentCacheActor.memoryWarningPurgeNotification, object: nil)
        await fulfillment(of: [delivered], timeout: 5)
        marker.cancel()
    }

    /// Polls `condition` until it holds or `timeout` elapses, checking it before the deadline on
    /// every pass.
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    // MARK: - Loaders

    // Revert-check: the `image = nil` in `AttachmentThumbnailLoader.dropImageIfNotShown`. Keep
    // the image and a row no view shows holds its bitmap through the warning.
    func testMemoryWarningPurge_loaderNoViewShows_dropsItsImage_andLoadsItAgainWhenShown() async {
        let center = NotificationCenter()
        let loads = LoadCounter()
        let loader = makeLoader(center: center, loads: loads)
        showFrame(in: loader)
        await waitUntil { loader.image != nil }
        loader.cancel()
        XCTAssertNotNil(loader.image, "A disappearance keeps the image for a scroll-back")

        await postPurgeAndDrainTheMainQueue(on: center)

        XCTAssertNil(loader.image)
        showFrame(in: loader)
        await waitUntil { loader.image != nil }
        XCTAssertEqual(loads.count, 2)
    }

    // Revert-check: the `guard !isShown` in `AttachmentThumbnailLoader.dropImageIfNotShown`.
    // Drop the image whatever the view and a row on screen goes blank at a warning.
    func testMemoryWarningPurge_loaderAViewShows_keepsItsImage() async {
        let center = NotificationCenter()
        let loads = LoadCounter()
        let loader = makeLoader(center: center, loads: loads)
        showFrame(in: loader)
        await waitUntil { loader.image != nil }

        await postPurgeAndDrainTheMainQueue(on: center)

        XCTAssertNotNil(loader.image)
        XCTAssertEqual(loads.count, 1)
    }

    // Revert-check: the `isShown = true` in `AttachmentThumbnailLoader.loadVideoThumbnail`. Leave
    // it out and a view shown again after a disappearance is still taken for gone, and its frame
    // is dropped on screen.
    func testMemoryWarningPurge_loaderShownAgainAfterADisappearance_keepsItsImage() async {
        let center = NotificationCenter()
        let loads = LoadCounter()
        let loader = makeLoader(center: center, loads: loads)
        showFrame(in: loader)
        await waitUntil { loader.image != nil }
        loader.cancel()
        // The view comes back with the image still held: the load finds it and loads nothing.
        showFrame(in: loader)
        XCTAssertEqual(loads.count, 1)

        await postPurgeAndDrainTheMainQueue(on: center)

        XCTAssertNotNil(loader.image)
    }

    // Revert-check, for each of these four: the `isShown = true` in
    // `AttachmentThumbnailLoader.load` (the first two) or `loadDownsampled` (the last two).
    // Without it a loader a view shows (a photo bubble, a PDF card, a draft's thumbnail, a grid
    // cell) is taken for gone, and a warning drops its image on screen.
    func testMemoryWarningPurge_afterAPreviewLoad_keepsTheImage() async throws {
        try await assertKeepsItsImageThroughAPurge(reloadingAfterACancel: false, show: loadPreview)
    }

    func testMemoryWarningPurge_afterAPreviewLoadCancelledAndAskedAgain_keepsTheImage() async throws {
        try await assertKeepsItsImageThroughAPurge(reloadingAfterACancel: true, show: loadPreview)
    }

    func testMemoryWarningPurge_afterADownsampledLoad_keepsTheImage() async throws {
        try await assertKeepsItsImageThroughAPurge(reloadingAfterACancel: false, show: loadDownsampledPreview)
    }

    func testMemoryWarningPurge_afterADownsampledLoadCancelledAndAskedAgain_keepsTheImage() async throws {
        try await assertKeepsItsImageThroughAPurge(reloadingAfterACancel: true, show: loadDownsampledPreview)
    }

    private static let previewAttachmentID = "local_purge_preview"
    private static let previewPath = "Previews/local_purge_preview.jpg"

    private func loadPreview(_ loader: AttachmentThumbnailLoader) {
        loader.load(attachmentId: Self.previewAttachmentID, previewPath: Self.previewPath)
    }

    private func loadDownsampledPreview(_ loader: AttachmentThumbnailLoader) {
        loader.loadDownsampled(
            attachmentId: Self.previewAttachmentID,
            localPath: nil,
            previewPath: Self.previewPath,
            targetSize: CGSize(width: 200, height: 200),
            isImage: true
        )
    }

    /// A view's load (and, where asked, a cancel and the same load again, as a row scrolled away
    /// and back), then a purge: the image is still there.
    private func assertKeepsItsImageThroughAPurge(
        reloadingAfterACancel: Bool,
        show: (AttachmentThumbnailLoader) -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let jpeg = try TestImageData.encoded(as: .jpeg, pixelSizes: [CGSize(width: 1_600, height: 1_200)])
        let center = NotificationCenter()
        let loader = AttachmentThumbnailLoader(
            cache: AttachmentCacheActor(loadAttachmentData: { _ in jpeg }, memoryWarningPurgeCenter: NotificationCenter()),
            memoryWarningPurgeCenter: center
        )
        show(loader)
        await waitUntil(file: file, line: line) { loader.image != nil }
        if reloadingAfterACancel {
            loader.cancel()
            show(loader)
        }

        await postPurgeAndDrainTheMainQueue(on: center)

        XCTAssertNotNil(loader.image, file: file, line: line)
    }

    // MARK: - The cache's post

    // Revert-check: the post in `AttachmentCacheActor.handleMemoryWarning`. Without it no loader
    // hears of a warning.
    func testHandleMemoryWarning_postsThePurgeForTheLoaders() async {
        let center = NotificationCenter()
        let cache = AttachmentCacheActor(loadAttachmentData: { _ in nil }, memoryWarningPurgeCenter: center)
        let posted = expectation(
            forNotification: AttachmentCacheActor.memoryWarningPurgeNotification,
            object: nil,
            notificationCenter: center
        )

        await cache.handleMemoryWarning()

        await fulfillment(of: [posted], timeout: 5)
    }

    /// The background trim empties the caches through `clearCache(level: .aggressive)` and must
    /// take nothing else, a loader's image included (`BackgroundMemoryTrim`).
    ///
    /// Revert-check: move the post from `AttachmentCacheActor.handleMemoryWarning` into
    /// `clearCache(level:)` and the trim posts it.
    func testAggressiveClear_postsNoPurge() async {
        let center = NotificationCenter()
        let cache = AttachmentCacheActor(loadAttachmentData: { _ in nil }, memoryWarningPurgeCenter: center)
        let posted = expectation(
            forNotification: AttachmentCacheActor.memoryWarningPurgeNotification,
            object: nil,
            notificationCenter: center
        )
        posted.isInverted = true

        await cache.clearCache(level: .aggressive)

        await fulfillment(of: [posted], timeout: 0.5)
    }

    // MARK: - The preview fallback

    // Revert-check: the `decodeSize:` of the preview fallback in
    // `AttachmentThumbnailLoader.loadDownsampled`. Without it the fallback decodes the preview
    // whole, 1,600 pixels wide, for a 200-point grid cell.
    func testLoadDownsampled_previewFallback_decodesThePreviewToCoverTheTarget() async throws {
        let jpeg = try TestImageData.encoded(as: .jpeg, pixelSizes: [CGSize(width: 1_600, height: 1_200)])
        let loader = AttachmentThumbnailLoader(
            cache: AttachmentCacheActor(loadAttachmentData: { _ in jpeg }, memoryWarningPurgeCenter: NotificationCenter()),
            memoryWarningPurgeCenter: NotificationCenter()
        )
        let target = CGSize(width: 200, height: 200)

        // No original on disk, so the downsample has nothing to read and the preview is used.
        loader.loadDownsampled(
            attachmentId: "local_grid_fallback",
            localPath: nil,
            previewPath: "Previews/local_grid_fallback.jpg",
            targetSize: target,
            isImage: true
        )
        await waitUntil { loader.image != nil }

        let expected = try XCTUnwrap(ThumbnailDecodeSize(points: target, displayScale: PlatformScreen.scale))
            .longerSide(forSourceOf: CGSize(width: 1_600, height: 1_200))
        XCTAssertLessThan(expected, 1_600)
        let pixelSize = try XCTUnwrap(loader.image).pixelSize
        XCTAssertEqual(max(pixelSize.width, pixelSize.height), expected)
    }

    // Revert-check: the `previewDecodeSize ??` of the preview fallback in
    // `AttachmentThumbnailLoader.loadDownsampled`. The preview is then decoded to the current
    // 120-point target, smaller than the widest frame, and a window that widens draws it soft.
    func testLoadDownsampled_previewFallback_decodesToTheDecodeSizeItIsGiven() async throws {
        let jpeg = try TestImageData.encoded(as: .jpeg, pixelSizes: [CGSize(width: 1_600, height: 1_200)])
        let loader = AttachmentThumbnailLoader(
            cache: AttachmentCacheActor(loadAttachmentData: { _ in jpeg }, memoryWarningPurgeCenter: NotificationCenter()),
            memoryWarningPurgeCenter: NotificationCenter()
        )
        let widestFrame = try XCTUnwrap(ThumbnailDecodeSize(points: CGSize(width: 400, height: 300), displayScale: 2))

        loader.loadDownsampled(
            attachmentId: "local_bubble_fallback",
            localPath: nil,
            previewPath: "Previews/local_bubble_fallback.jpg",
            targetSize: CGSize(width: 120, height: 90),
            isImage: true,
            previewDecodeSize: widestFrame
        )
        await waitUntil { loader.image != nil }

        let pixelSize = try XCTUnwrap(loader.image).pixelSize
        XCTAssertEqual(
            max(pixelSize.width, pixelSize.height),
            widestFrame.longerSide(forSourceOf: CGSize(width: 1_600, height: 1_200))
        )
    }

    /// The bubble is a view, so that it names its widest frame to the fallback is pinned from
    /// source.
    ///
    /// Revert-check: drop `previewDecodeSize:` from `ImageAttachmentBubble`'s `loadDownsampled`.
    func testImageBubble_flattenedImageFallback_namesItsWidestFrame() throws {
        let source = try repositorySource("esc-chatmail/Views/Components/Attachments/ImageAttachmentBubble.swift")
        let call = try XCTUnwrap(source.range(of: "thumbnailLoader.loadDownsampled("))
        let rest = source[call.upperBound...]
        let close = try XCTUnwrap(rest.range(of: "\n            )"))
        XCTAssertTrue(rest[..<close.lowerBound].contains("previewDecodeSize: previewDecodeSize"))
    }
}
