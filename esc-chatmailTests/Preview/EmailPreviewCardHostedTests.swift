#if os(iOS)
import SwiftUI
import CoreData
import UIKit
import XCTest
@testable import esc_chatmail

@MainActor
final class EmailPreviewCardHostedTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!
    private var directory: URL!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        context = stack.makeMainQueueViewContext()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        context = nil
        stack = nil
        super.tearDown()
    }

    func testNativeCard_remountStartsAtSettledHeightAcrossGatedLoad() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        let firstPlaceholder = await sample(host)
        XCTAssertEqual(firstPlaceholder, 160, accuracy: 0.5)
        fixture.pipeline.release(.newsletter(Self.newsletter))
        _ = await sample(host)
        try await wait { fixture.memo.height(for: fixture.key) != nil }
        let settled = await sample(host)
        XCTAssertNotEqual(settled, 160, accuracy: 1)
        fixture.mounted = false
        _ = await sample(host)
        fixture.heights.removeAll()
        fixture.mounted = true
        try await wait { fixture.pipeline.requests.count == 2 }
        let beforeRelease = await sample(host)
        fixture.pipeline.release(.newsletter(Self.newsletter))
        _ = await sample(host)
        try await wait { fixture.pipeline.pendingCount == 0 }
        let afterRelease = await sample(host)
        print("CARD_NATIVE_HEIGHTS first=\(firstPlaceholder),\(settled) remount=\(beforeRelease),\(afterRelease) requests=\(fixture.pipeline.requests.count)")
        XCTAssertEqual(beforeRelease, settled, accuracy: 0.5)
        XCTAssertEqual(afterRelease, settled, accuracy: 0.5)
        XCTAssertFalse(fixture.heights.isEmpty)
        XCTAssertTrue(fixture.heights.allSatisfy { abs($0 - settled) < 0.5 }, "\(fixture.heights)")
    }

    func testSnapshotCard_remountStartsAtSettledHeightAcrossGatedLoad() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        let initial = await sample(host)
        fixture.pipeline.release(.html(Self.payload(dark: false)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 1 }
        let snapshotPlaceholder = await sample(host)
        XCTAssertNil(fixture.memo.height(for: fixture.key), "A loading snapshot is not a settled card")
        fixture.renderer.releaseNext()
        _ = await sample(host)
        try await wait { fixture.memo.height(for: fixture.key) == 240 }
        let settled = await sample(host)
        fixture.mounted = false
        _ = await sample(host)
        fixture.heights.removeAll()
        fixture.lookup.blockNext = true
        fixture.mounted = true
        try await wait { fixture.pipeline.requests.count == 2 }
        let beforePipeline = await sample(host)
        fixture.pipeline.release(.html(Self.payload(dark: false)))
        _ = await sample(host)
        try await wait { fixture.lookup.isWaiting }
        let duringLookup = await sample(host)
        fixture.lookup.release()
        let afterPipeline = await sample(host)
        print("CARD_SNAPSHOT_HEIGHTS first=\(initial),\(snapshotPlaceholder),\(settled) remount=\(beforePipeline),\(duringLookup),\(afterPipeline) pipeline=\(fixture.pipeline.requests.count) renderer=\(fixture.renderer.requests.count)")
        XCTAssertEqual(initial, 160, accuracy: 0.5)
        XCTAssertEqual(snapshotPlaceholder, 180, accuracy: 0.5)
        XCTAssertEqual(settled, 240, accuracy: 0.5)
        XCTAssertEqual(beforePipeline, settled, accuracy: 0.5)
        XCTAssertEqual(duringLookup, settled, accuracy: 0.5)
        XCTAssertEqual(afterPipeline, settled, accuracy: 0.5)
        XCTAssertFalse(fixture.heights.isEmpty)
        XCTAssertTrue(fixture.heights.allSatisfy { abs($0 - settled) < 0.5 }, "\(fixture.heights)")
        XCTAssertEqual(fixture.renderer.requests.count, 1)
    }

    func testAppearanceChange_waitsAtSameHeightAndNeverRendersOldHTMLWithNewAppearance() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        fixture.pipeline.release(.html(Self.payload(dark: false)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 1 }
        fixture.renderer.releaseNext()
        _ = await sample(host)
        try await wait { fixture.memo.height(for: fixture.key) == 240 }
        let light = await sample(host)
        let lightPixels = redPixelCount(host)
        let firstTransitionHeight = fixture.heights.count
        fixture.dark = true
        try await wait { fixture.pipeline.requests.count == 2 }
        let pipelineWait = await sample(host)
        let pipelinePixels = redPixelCount(host)
        XCTAssertEqual(fixture.renderer.requests.count, 1)
        fixture.pipeline.release(.html(Self.payload(dark: true)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 2 }
        let renderWait = await sample(host)
        let renderPixels = redPixelCount(host)
        XCTAssertEqual(fixture.renderer.requests.map(\.html), ["light synthetic", "dark synthetic"])
        XCTAssertEqual(fixture.renderer.requests.map(\.isDarkMode), [false, true])
        XCTAssertNotEqual(fixture.renderer.requests[0].cacheKey, fixture.renderer.requests[1].cacheKey)
        fixture.renderer.releaseNext()
        let finished = await sample(host)
        let finishedPixels = redPixelCount(host)
        XCTAssertGreaterThan(lightPixels, 1_000)
        XCTAssertEqual(pipelinePixels, 0)
        XCTAssertEqual(renderPixels, 0)
        XCTAssertGreaterThan(finishedPixels, 1_000)
        print("CARD_APPEARANCE_PIXELS light=\(lightPixels) pipeline=\(pipelinePixels) render=\(renderPixels) finished=\(finishedPixels)")
        print("CARD_APPEARANCE_HEIGHTS \(light),\(pipelineWait),\(renderWait),\(finished) pipeline=\(fixture.pipeline.requests.count) renderer=\(fixture.renderer.requests.count)")
        XCTAssertEqual(pipelineWait, light, accuracy: 0.5)
        XCTAssertEqual(renderWait, light, accuracy: 0.5)
        XCTAssertEqual(finished, light, accuracy: 0.5)
        XCTAssertTrue(fixture.heights.dropFirst(firstTransitionHeight).allSatisfy { abs($0 - light) < 0.5 }, "\(fixture.heights)")
    }

    func testAppearanceChange_failedSnapshotKeepsHeightUntilLiveFallbackMeasures() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        fixture.pipeline.release(.html(Self.payload(dark: false)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 1 }
        fixture.renderer.releaseNext()
        _ = await sample(host)
        try await wait { fixture.memo.height(for: fixture.key) == 240 }
        let settled = await sample(host)
        fixture.dark = true
        try await wait { fixture.pipeline.requests.count == 2 }
        let darkPayload = HTMLPreviewPayload(
            html: "<html><body><p>Synthetic dark fallback</p></body></html>",
            previewCacheKey: UUID().uuidString,
            isDarkMode: true
        )
        fixture.pipeline.release(.html(darkPayload))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 2 }
        let waiting = await sample(host)
        let beforeFailure = fixture.heights.count
        fixture.renderer.failNext()
        let fallback = await sample(host)
        let observed = Array(fixture.heights.dropFirst(beforeFailure))
        print("CARD_DARK_FAILURE_HEIGHTS settled=\(settled) waiting=\(waiting) fallback=\(fallback) changes=\(observed)")
        XCTAssertEqual(waiting, settled, accuracy: 0.5)
        XCTAssertNotEqual(fallback, 180, accuracy: 0.5)
        XCTAssertFalse(observed.contains { abs($0 - 180) < 0.5 }, "Unexpected default height: \(observed)")
        try await wait(timeout: 30) {
            guard let height = fixture.memo.height(for: fixture.key) else { return false }
            return height > 0 && height != settled
        }
        let measured = await sample(host)
        XCTAssertEqual(fixture.memo.height(for: fixture.key), measured)
        let throughMeasurement = Array(fixture.heights.dropFirst(beforeFailure))
        XCTAssertFalse(throughMeasurement.contains { abs($0 - 180) < 0.5 }, "Unexpected default height: \(throughMeasurement)")
        print("CARD_DARK_FALLBACK_MEASURED \(measured) changes=\(throughMeasurement)")
        fixture.renderer.failAll()
    }

    func testMiniFallbackHeight_prefersCachedMeasurementThenSeed() {
        XCTAssertEqual(MiniEmailWebView.initialPreviewHeight(cachedHeight: 205, seedHeight: 240), 205)
        XCTAssertEqual(MiniEmailWebView.initialPreviewHeight(cachedHeight: nil, seedHeight: 240), 240)
        XCTAssertEqual(MiniEmailWebView.initialPreviewHeight(cachedHeight: nil, seedHeight: nil), HTMLPreviewSizing.defaultPreviewHeight)
        XCTAssertEqual(MiniEmailWebView.initialPreviewHeight(cachedHeight: nil, seedHeight: 1_000), HTMLPreviewSizing.clampedHeight(1_000))
    }

    func testPendingLoad_afterAccountRotationCannotPublishOrWriteHeight() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        let before = await sample(host)
        let old = try XCTUnwrap(fixture.memo.captureAccountGeneration())
        fixture.memo.closeAccountWorkAndClear()
        fixture.memo.reopenAccountWork()
        let current = try XCTUnwrap(fixture.memo.captureAccountGeneration())
        XCTAssertNotEqual(old, current)
        fixture.dark = true
        try await wait { fixture.pipeline.requests.count == 2 }
        fixture.pipeline.release(.newsletter(Self.newsletter))
        fixture.pipeline.release(.newsletter(Self.newsletter))
        let after = await sample(host)
        fixture.memo.record(220, for: fixture.key, generation: old)
        XCTAssertNil(fixture.memo.height(for: fixture.key))
        XCTAssertEqual(before, 160, accuracy: 0.5)
        XCTAssertEqual(after, before, accuracy: 0.5)
    }

    func testMountedCard_widthChangesKeepTheCardAndDoNotReload() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        fixture.pipeline.release(.newsletter(Self.newsletter))
        _ = await sample(host)
        try await wait { fixture.memo.height(for: fixture.key) != nil }
        let settled = await sample(host)
        for width: CGFloat in [321, 322, 323] {
            fixture.width = width
            let height = await sample(host)
            XCTAssertEqual(height, settled, accuracy: 0.5)
            XCTAssertEqual(fixture.pipeline.requests.count, 1)
            XCTAssertEqual(fixture.memo.height(for: fixture.key), settled)
        }
    }

    func testResize_doesNotCancelAnOpenInProgress() async throws {
        let source = try repositorySource("esc-chatmail/Views/Chat/MessageContentView.swift")
        XCTAssertTrue(source.contains(".id(message.id)"))
        try enableHostedAccessibility()
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        fixture.pipeline.release(.newsletter(Self.newsletter))
        _ = await sample(host)
        try await wait { fixture.opener.warmCount > 0 }
        fixture.opener.holdWarm = true
        let card = try XCTUnwrap(HostedAccessibility.elements(in: host.view).first {
            $0.label.contains("Synthetic newsletter title")
        })
        XCTAssertTrue(card.activate())
        try await wait { fixture.opener.isWaiting }
        fixture.width = 340
        _ = await sample(host)
        XCTAssertEqual(fixture.pipeline.requests.count, 1)
        fixture.opener.release()
        try await wait { fixture.opened == 1 }
        XCTAssertFalse(fixture.opener.wasCancelled)
    }

    func testUnavailablePreview_remountUsesFallbackHeight() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        fixture.pipeline.release(nil)
        _ = await sample(host)
        do {
            try await wait { fixture.memo.height(for: fixture.key) != nil }
        } catch {
            XCTFail("The fallback never recorded its measured height")
            return
        }
        let fallback = await sample(host)
        fixture.mounted = false
        _ = await sample(host)
        fixture.heights.removeAll()
        fixture.mounted = true
        try await wait { fixture.pipeline.requests.count == 2 }
        let waiting = await sample(host)
        XCTAssertEqual(waiting, fallback, accuracy: 0.5)
        fixture.pipeline.release(nil)
        let finished = await sample(host)
        XCTAssertEqual(finished, fallback, accuracy: 0.5)
        print("CARD_EMPTY_FALLBACK_HEIGHTS \(fallback),\(waiting),\(finished)")
    }

    func testSnapshotFailure_remountUsesMeasuredLiveFallbackHeight() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        let payload = HTMLPreviewPayload(html: "<html><body><p>Synthetic fallback</p></body></html>", previewCacheKey: UUID().uuidString, isDarkMode: false)
        try await wait { fixture.pipeline.requests.count == 1 }
        fixture.pipeline.release(.html(payload))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 1 }
        XCTAssertNil(fixture.memo.height(for: fixture.key))
        fixture.renderer.failNext()
        _ = await sample(host)
        do {
            try await wait(timeout: 30) { fixture.memo.height(for: fixture.key) != nil }
        } catch {
            XCTFail("The fallback never recorded its measured height")
            return
        }
        let fallback = await sample(host)
        XCTAssertEqual(fixture.memo.height(for: fixture.key), fallback)
        fixture.mounted = false
        _ = await sample(host)
        fixture.heights.removeAll()
        fixture.lookup.blockNext = true
        fixture.mounted = true
        try await wait { fixture.pipeline.requests.count == 2 }
        let waiting = await sample(host)
        XCTAssertEqual(waiting, fallback, accuracy: 0.5)
        fixture.pipeline.release(.html(payload))
        _ = await sample(host)
        try await wait { fixture.lookup.isWaiting }
        let snapshotWait = await sample(host)
        XCTAssertEqual(snapshotWait, fallback, accuracy: 0.5)
        let previousRequests = fixture.renderer.requests.count
        fixture.lookup.release()
        try await wait { fixture.renderer.requests.count > previousRequests }
        fixture.renderer.failAll()
        let finished = await sample(host)
        XCTAssertEqual(finished, fallback, accuracy: 0.5)
        print("CARD_LIVE_FALLBACK_HEIGHTS \(fallback),\(waiting),\(snapshotWait),\(finished)")
    }

    func testSourceChange_clearsOldImageWhileReplacementIsPending() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        fixture.pipeline.release(.html(Self.payload(dark: false)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 1 }
        fixture.renderer.releaseNext()
        try await wait { fixture.memo.height(for: fixture.key) == 240 }
        _ = await sample(host)
        XCTAssertGreaterThan(redPixelCount(host), 1_000)
        fixture.revision = 1
        try await wait { fixture.pipeline.requests.count == 2 }
        let pendingHeight = await sample(host)
        XCTAssertEqual(pendingHeight, 240, accuracy: 0.5)
        XCTAssertEqual(redPixelCount(host), 0)
        fixture.pipeline.release(.html(HTMLPreviewPayload(html: "new source synthetic", previewCacheKey: "new-source", isDarkMode: false)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 2 }
        fixture.renderer.releaseNext()
        _ = await sample(host)
    }

    func testSnapshotRequest_usesGeneratingAppearanceEvenIfPayloadIsDelayed() async throws {
        let fixture = makeFixture()
        fixture.dark = true
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        XCTAssertTrue(fixture.pipeline.requests[0].isDarkMode)
        // A delayed light payload must never become a light-HTML/dark-render request.
        fixture.pipeline.release(.html(Self.payload(dark: false)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 1 }
        XCTAssertEqual(fixture.renderer.requests[0].html, "light synthetic")
        XCTAssertFalse(fixture.renderer.requests[0].isDarkMode)
        fixture.renderer.releaseNext()
        _ = await sample(host)
    }

    func testAppearanceReplacement_accountRotationRejectsPendingSnapshot() async throws {
        let fixture = makeFixture()
        let host = try mount(fixture)
        try await wait { fixture.pipeline.requests.count == 1 }
        fixture.pipeline.release(.html(Self.payload(dark: false)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 1 }
        fixture.renderer.releaseNext()
        _ = await sample(host)
        try await wait { fixture.memo.height(for: fixture.key) == 240 }
        fixture.dark = true
        try await wait { fixture.pipeline.requests.count == 2 }
        fixture.pipeline.release(.html(Self.payload(dark: true)))
        _ = await sample(host)
        try await wait { fixture.renderer.requests.count == 2 }
        let before = await sample(host)
        let oldMemo = try XCTUnwrap(fixture.memo.captureAccountGeneration())
        let capturedCache = await fixture.cache.captureAccountGeneration()
        let oldCache = try XCTUnwrap(capturedCache)
        fixture.memo.closeAccountWorkAndClear()
        try await fixture.cache.closeAccountWorkAndClear()
        fixture.memo.reopenAccountWork()
        try await fixture.cache.reopenAccountWork()
        XCTAssertFalse(fixture.memo.isAccountGenerationCurrent(oldMemo))
        let isCurrent = await fixture.cache.isAccountGenerationCurrent(oldCache)
        XCTAssertFalse(isCurrent)
        fixture.renderer.releaseNext()
        _ = await sample(host)
        XCTAssertNil(fixture.memo.height(for: fixture.key))
        let darkKey = try XCTUnwrap(fixture.renderer.requests.last?.cacheKey)
        let cached = await fixture.cache.load(for: darkKey)
        XCTAssertNil(cached)
        XCTAssertEqual(redPixelCount(host), 0)
        XCTAssertEqual(before, 240, accuracy: 0.5)
        print("CARD_ROTATION renderer=\(fixture.renderer.requests.count) pendingHeight=\(before)")
    }

    func testMemoSeparatesMessageAndWidth() throws {
        let memo = EmailPreviewCardHeightMemo()
        let generation = try XCTUnwrap(memo.captureAccountGeneration())
        memo.record(240, for: .init(messageID: "one", transcriptWidth: 320), generation: generation)
        XCTAssertNil(memo.height(for: .init(messageID: "one", transcriptWidth: 321)))
        XCTAssertNil(memo.height(for: .init(messageID: "two", transcriptWidth: 320)))
    }

    private static let newsletter = NewsletterPreviewModel(
        title: "Synthetic newsletter title", subtitle: "A subtitle", snippet: "A short synthetic preview with no private mail.",
        heroImageURL: nil, heroImageDisplayMode: .fill, sourceLabel: "Example", sourceDomain: nil
    )
    private static func payload(dark: Bool) -> HTMLPreviewPayload {
        HTMLPreviewPayload(html: dark ? "dark synthetic" : "light synthetic", previewCacheKey: dark ? "dark" : "light", isDarkMode: dark)
    }
    private func makeFixture() -> Fixture {
        let message = MessageBuilder().withId(UUID().uuidString).withSubject("Synthetic").withSender(email: "test@example.com", name: "Test").build(in: context)
        return Fixture(row: ChatMessageRowModelMapper.map(message), context: context, directory: directory)
    }
    private func mount(_ fixture: Fixture) throws -> UIHostingController<HostedCard> {
        let host = try mountInTestWindow(HostedCard(fixture: fixture))
        let frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        host.view.window?.frame = frame
        host.view.frame = frame
        host.view.window?.makeKeyAndVisible()
        host.view.window?.layoutIfNeeded()
        host.view.layoutIfNeeded()
        return host
    }
    private func sample(_ host: UIHostingController<HostedCard>) async -> CGFloat {
        for _ in 0..<4 {
            try? await Task.sleep(nanoseconds: 25_000_000)
            _ = host.sizeThatFits(in: CGSize(width: 320, height: 800))
            host.view.window?.setNeedsLayout()
            host.view.window?.layoutIfNeeded()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            _ = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
        }
        return host.rootView.fixture.heights.last ?? 0
    }
    private func redPixelCount(_ host: UIHostingController<HostedCard>) -> Int {
        let image = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        guard let cgImage = image.cgImage else { return 0 }
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return 0 }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var count = 0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            if bytes[offset] > 220 && bytes[offset + 1] < 40 && bytes[offset + 2] < 40 { count += 1 }
        }
        return count
    }
    private func wait(timeout: TimeInterval = 5, line: UInt = #line, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition() {
            if ProcessInfo.processInfo.systemUptime >= deadline { print("CARD_WAIT_TIMEOUT line=\(line)"); throw WaitError.timeout }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
    private enum WaitError: Error { case timeout }
}

@MainActor
private final class Fixture: ObservableObject {
    @Published var mounted = true
    @Published var dark = false
    @Published var row: ChatMessageRowModel
    @Published var width: CGFloat = 320
    @Published var revision = 0
    let context: NSManagedObjectContext
    let memo = EmailPreviewCardHeightMemo()
    let pipeline = PreviewGate()
    let renderer = SnapshotGate()
    let lookup = SnapshotLookupGate()
    let cache: EmailPreviewSnapshotCache
    var heights: [CGFloat] = []
    var opened = 0
    let opener = EmptyOpener()
    let warmer = EmptyWarmer()
    var key: EmailPreviewCardHeightMemo.Key { .init(messageID: row.id, transcriptWidth: width) }
    init(row: ChatMessageRowModel, context: NSManagedObjectContext, directory: URL) {
        self.row = row
        self.context = context
        self.cache = EmailPreviewSnapshotCache(cacheDirectory: directory)
    }
}

private struct HostedCard: View {
    @ObservedObject var fixture: Fixture
    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 0) {
            if fixture.mounted {
                EmailContentSection(message: fixture.row, onOpenFullMessage: { _ in fixture.opened += 1 },
                    originalEmailSourceWarmer: fixture.warmer, fullEmailOpener: fixture.opener,
                    sourceRevision: fixture.revision, transcriptWidth: fixture.width, heightMemo: fixture.memo,
                    snapshotCache: fixture.cache,
                    snapshotCacheLookup: { key, generation in
                        await fixture.lookup.load(cache: fixture.cache, key: key, generation: generation)
                    }, snapshotRenderer: fixture.renderer,
                    loadPreview: { await fixture.pipeline.load($0) })
                    .id(fixture.row.id)
                    .environment(\.managedObjectContext, fixture.context)
                    .environment(\.colorScheme, fixture.dark ? .dark : .light)
                    .frame(width: 320)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: HostedHeightKey.self, value: proxy.size.height)
                    })
                    .onPreferenceChange(HostedHeightKey.self) { height in
                        if height > 0 { fixture.heights.append(height) }
                    }
            }
        }.fixedSize(horizontal: false, vertical: true)
        }.frame(width: 320, height: 600)
    }
}

private struct HostedHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

@MainActor
private final class PreviewGate {
    private(set) var requests: [EmailPreviewPipelineRequest] = []
    private var pending: [CheckedContinuation<EmailPreviewRenderModel?, Never>] = []
    var pendingCount: Int { pending.count }
    func load(_ request: EmailPreviewPipelineRequest) async -> EmailPreviewRenderModel? {
        requests.append(request)
        return await withCheckedContinuation { pending.append($0) }
    }
    func release(_ model: EmailPreviewRenderModel?) { pending.removeFirst().resume(returning: model) }
}

@MainActor
private final class SnapshotLookupGate {
    var blockNext = false
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }
    func load(cache: EmailPreviewSnapshotCache, key: String, generation: EmailPreviewSnapshotCacheAccountGeneration) async -> EmailPreviewSnapshotCacheEntry? {
        if blockNext {
            blockNext = false
            await withCheckedContinuation { continuation = $0 }
        }
        return await cache.load(for: key, expectedAccountGeneration: generation)
    }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor
private final class SnapshotGate: EmailPreviewSnapshotRendering {
    private(set) var requests: [EmailPreviewSnapshotRequest] = []
    private var pending: [(EmailPreviewSnapshotRequest, CheckedContinuation<EmailPreviewSnapshotResult, Error>)] = []
    func render(request: EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult {
        requests.append(request)
        return try await withCheckedThrowingContinuation { pending.append((request, $0)) }
    }
    func failNext() {
        let (_, continuation) = pending.removeFirst()
        continuation.resume(throwing: TestFailure.render)
    }
    func failAll() {
        while !pending.isEmpty { failNext() }
    }
    private enum TestFailure: Error { case render }
    func releaseNext() {
        let (request, continuation) = pending.removeFirst()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
        }
        continuation.resume(returning: EmailPreviewSnapshotResult(image: image, displayHeight: 240, pixelScale: 1, cacheKey: request.cacheKey, isComplete: true))
    }
}
private struct EmptyWarmer: OriginalEmailSourceWarming {
    func warmOriginalEmailSource(request: OriginalEmailWarmRequest) async {}
}
@MainActor
private final class EmptyOpener: FullEmailOpening {
    var warmCount = 0
    var holdWarm = false
    var wasCancelled = false
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }
    func warm(request: OriginalEmailWarmRequest, message: Message?) async {
        warmCount += 1
        guard holdWarm else { return }
        await withCheckedContinuation { continuation = $0 }
        wasCancelled = Task.isCancelled
    }
    func release() { continuation?.resume(); continuation = nil }
    func preparedOpenArtifact(request: OriginalEmailWarmRequest, message: Message?, width: CGFloat?) -> EmailReaderPreparedArtifact? { nil }
}
#endif
