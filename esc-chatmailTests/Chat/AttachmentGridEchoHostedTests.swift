import CoreData
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import XCTest
@testable import esc_chatmail

/// Uses the real grid and thumbnail cache with synthetic, file-backed photos in the test host.
@MainActor
final class AttachmentGridEchoHostedTests: XCTestCase {
    func testAttachmentGridView_echoReplacesOwnPhoto_neverDropsImage() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let coreDataStack = CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
        let token = MockTokenManager()
        let auth = AuthSession(tokenManagerProvider: { MockTokenManager() }, keychainService: MockKeychainService(),
                               userDefaults: UserDefaults(suiteName: "GridEcho.\(UUID().uuidString)")!,
                               clearConversationCaches: {}, cleanupDownloads: {}, resetCoreDataStore: {}, clearAttachmentCache: {})
        let downloader = AttachmentDownloader(apiClient: MockGmailAPIClient(), coreDataStack: coreDataStack)
        let dependencies = Dependencies(coreDataStack: coreDataStack, keychainService: MockKeychainService(),
                                        authSession: auth, tokenManager: token,
                                        gmailAPIClient: GmailAPIClient(tokenManager: token), attachmentDownloader: downloader)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var paths: [String] = []
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
        AttachmentPaths.setupDirectories()
        let sendID = UUID().uuidString
        let header = MimeBuilder.messageId(forOptimisticMessageID: sendID)
        let optimistic = MessageBuilder().withId(sendID).fromMe().build(in: context)
        optimistic.messageId = header
        let echo = MessageBuilder().withId("synthetic-echo").fromMe().build(in: context)
        echo.messageId = header
        func photo(_ name: String, _ color: PlatformColor, message: Message) throws -> Attachment {
            let item = try FileBackedAttachmentFixture.make(name, state: .uploaded, bytes: nil, in: context, directory: directory)
            let isEcho = message.objectID == echo.objectID
            if isEcho { item.id = "synthetic-gmail-\(UUID().uuidString)" }
            item.mimeType = "image/png"
            item.byteSize = 400_000
            item.width = 300
            item.height = 300
            item.message = message
            #if os(iOS)
            let data = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300)).pngData { renderer in
                color.setFill()
                renderer.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
            }
            #else
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 300, pixelsHigh: 300,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            color.setFill()
            NSRect(x: 0, y: 0, width: 300, height: 300).fill()
            NSGraphicsContext.restoreGraphicsState()
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            #endif
            let fixtureFile = directory.appendingPathComponent("\(UUID().uuidString).png")
            try data.write(to: fixtureFile)
            let path = isEcho
                ? AttachmentPaths.previewPath(messageId: message.id, attachmentId: item.id!, ext: "png")
                : AttachmentPaths.previewPath(idOrUUID: item.id!, ext: "png")
            XCTAssertTrue(AttachmentPaths.saveData(try Data(contentsOf: fixtureFile), to: path))
            paths.append(path)
            item.previewURL = path
            item.localURL = nil
            return item
        }
        let first = try photo("one.png", .red, message: optimistic)
        let duplicateA = try photo("two.png", .green, message: optimistic)
        let duplicateB = try photo("two.png", .green, message: optimistic)
        let replacement = try photo("one.png", .blue, message: echo)
        let echoDuplicateA = try photo("two.png", .green, message: echo)
        let echoDuplicateB = try photo("two.png", .green, message: echo)
        echoDuplicateA.gmailPartID = "synthetic-part-2"
        echoDuplicateA.gmailPartOrdinal = 2
        echoDuplicateB.gmailPartID = "synthetic-part-3"
        echoDuplicateB.gmailPartOrdinal = 3
        try context.save()
        XCTAssertEqual(echo.attachmentsForForwarding.filter { $0.filename == "two.png" }.count, 2)
        XCTAssertEqual(Set([echoDuplicateA.verifiedGmailPartID, echoDuplicateB.verifiedGmailPartID].compactMap { $0 }),
                       Set(["synthetic-part-2", "synthetic-part-3"]))
        let replacementPath = try XCTUnwrap(replacement.previewURL)
        replacement.previewURL = nil
        let before = ChatMessageRowModelMapper.map(optimistic)
        let after = ChatMessageRowModelMapper.map(echo)
        XCTAssertEqual(before.displayIdentity, after.displayIdentity)
        XCTAssertNotEqual(first.objectID, replacement.objectID)
        let identities = ChatAttachmentDisplayIdentity.identities(for: before.attachments, message: before.displayIdentity)
        XCTAssertEqual(identities[duplicateA.objectID], .attachment(duplicateA.objectID))
        XCTAssertEqual(identities[duplicateB.objectID], .attachment(duplicateB.objectID))
        XCTAssertNotEqual(identities[duplicateA.objectID], identities[duplicateB.objectID])
        let fixture = GridEchoFixture(row: before)
        let root = GridEchoRoot(fixture: fixture)
            .environmentObject(dependencies).environment(\.managedObjectContext, context)
        #if os(iOS)
        let host = try mountInTestWindow(root)
        #else
        let host = MacOffscreenHost(window: try makeTestHostWindow(), size: CGSize(width: 300, height: 300), rootView: root)
        defer { host.close() }
        #endif
        try await wait {
            let counts = self.colorCounts(host)
            return counts.red > 1_000 && counts.green > counts.red * 3 / 2
        }
        fixture.row = after
        // Hold the new photo unavailable until the mounted grid has processed the swap.
        // This makes the boundary observable even when the replacement decodes in one frame.
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertGreaterThan(colorCounts(host).red, 1_000, "The old photo disappeared at the echo boundary")
        replacement.previewURL = replacementPath
        fixture.row = ChatMessageRowModelMapper.map(echo)
        var sawBlue = false
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds: 10_000_000)
            let counts = colorCounts(host)
            XCTAssertGreaterThan(counts.red + counts.blue, 1_000, "Photo disappeared during the echo")
            if counts.blue > 1_000 { sawBlue = true; break }
        }
        XCTAssertTrue(sawBlue, "The replacement photo never appeared")
    }

    private func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { throw WaitError.timeout }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
    private enum WaitError: Error { case timeout }

    #if os(iOS)
    private func colorCounts<Content: View>(_ host: UIHostingController<Content>) -> (red: Int, green: Int, blue: Int) {
        let image = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        guard let cg = image.cgImage else { return (0, 0, 0) }
        return colorCounts(cg)
    }
    #else
    private func colorCounts(_ host: MacOffscreenHost) -> (red: Int, green: Int, blue: Int) {
        let view = host.hostingView
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return (0, 0, 0) }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let cg = bitmap.cgImage else { return (0, 0, 0) }
        return colorCounts(cg)
    }
    #endif

    private func colorCounts(_ cg: CGImage) -> (red: Int, green: Int, blue: Int) {
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return (0, 0, 0) }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        var red = 0, green = 0, blue = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            if bytes[i] > 200 && bytes[i + 1] < 60 && bytes[i + 2] < 60 { red += 1 }
            if bytes[i + 1] > 200 && bytes[i] < 60 && bytes[i + 2] < 60 { green += 1 }
            if bytes[i + 2] > 200 && bytes[i] < 60 && bytes[i + 1] < 60 { blue += 1 }
        }
        return (red, green, blue)
    }
}

@MainActor private final class GridEchoFixture: ObservableObject {
    @Published var row: ChatMessageRowModel
    init(row: ChatMessageRowModel) { self.row = row }
}

private struct GridEchoRoot: View {
    @ObservedObject var fixture: GridEchoFixture
    var body: some View {
        AttachmentGridView(
            attachments: fixture.row.attachments,
            attachmentIdentities: ChatAttachmentDisplayIdentity.identities(for: fixture.row.attachments, message: fixture.row.displayIdentity)
        )
        .frame(width: 300, height: 300)
        .id(fixture.row.displayIdentity)
    }
}

#if os(iOS)
/// Exercises the visible download through the real grid and downloader after a retained view
/// receives a different attachment object. All addresses and payloads are synthetic.
@MainActor
final class AttachmentEchoDownloadHostedTests: XCTestCase {
    func testSinglePhoto_echoQueued_startsVisibleDownload() async throws {
        try await exerciseEcho(grid: false)
    }

    func testGridPhoto_echoQueued_startsVisibleDownload() async throws {
        try await exerciseEcho(grid: true)
    }

    private func exerciseEcho(grid: Bool) async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let optimisticID = UUID().uuidString
        let header = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let optimistic = MessageBuilder().withId(optimisticID).fromMe().build(in: context)
        optimistic.messageId = header
        let echo = MessageBuilder().withId("echo-\(UUID().uuidString)").fromMe().build(in: context)
        echo.messageId = header
        let complete = MessageBuilder().withId("complete-\(UUID().uuidString)").fromMe().build(in: context)
        complete.messageId = header
        func photo(_ id: String, _ name: String, _ message: Message, queued: Bool) -> Attachment {
            let item = AttachmentBuilder().withId(id).asImage().withFilename(name)
                .withByteSize(100).forMessage(message).build(in: context)
            item.state = queued ? .queued : .uploading
            return item
        }
        _ = photo("local_\(UUID().uuidString)", "one.jpg", optimistic, queued: false)
        let completeID = "remote-\(UUID().uuidString)"
        let completePhoto = photo(completeID, "one.jpg", complete, queued: false)
        AttachmentPaths.setupDirectories()
        let completePath = AttachmentPaths.originalPath(messageId: complete.id, attachmentId: completeID, ext: "jpg")
        XCTAssertTrue(AttachmentPaths.saveData(Data("synthetic".utf8), to: completePath))
        defer { AttachmentPaths.deleteFile(at: completePath) }
        completePhoto.localURL = completePath
        completePhoto.state = .downloaded
        let echoID = "remote-\(UUID().uuidString)"
        _ = photo(echoID, "one.jpg", echo, queued: true)
        if grid {
            _ = photo("local_\(UUID().uuidString)", "two.jpg", optimistic, queued: false)
            _ = photo("remote-\(UUID().uuidString)", "two.jpg", echo, queued: false)
            _ = photo("remote-\(UUID().uuidString)", "two.jpg", complete, queued: false)
        }
        try context.save()
        let api = MockGmailAPIClient()
        let calls = EchoDownloadCalls()
        api.getAttachmentOperation = { messageID, attachmentID in
            await calls.record(messageID, attachmentID)
            throw URLError(.notConnectedToInternet)
        }
        let downloader = AttachmentDownloader(apiClient: api,
            coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer))
        let dependencies = Dependencies(attachmentDownloader: downloader)
        let before = ChatMessageRowModelMapper.map(optimistic)
        let after = ChatMessageRowModelMapper.map(echo)
        XCTAssertEqual(before.displayIdentity, after.displayIdentity)
        let fixture = GridEchoFixture(row: before)
        let host = try mountInTestWindow(GridEchoRoot(fixture: fixture)
            .environmentObject(dependencies).environment(\.managedObjectContext, context))
        host.view.window?.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 200_000_000)
        let initialCalls = await calls.snapshot()
        XCTAssertTrue(initialCalls.isEmpty)
        fixture.row = ChatMessageRowModelMapper.map(complete)
        try await Task.sleep(nanoseconds: 200_000_000)
        let completeCalls = await calls.snapshot()
        XCTAssertTrue(completeCalls.isEmpty, "A self-contained replacement needs no download")
        fixture.row = after
        for _ in 0..<300 {
            if await calls.snapshot().count > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let observed = await calls.snapshot()
        XCTAssertEqual(observed, ["\(echo.id):\(echoID)"])
        try await Task.sleep(nanoseconds: 200_000_000)
        let finalCalls = await calls.snapshot()
        XCTAssertEqual(finalCalls, observed, "The replacement must not start a duplicate request")
    }
}

private actor EchoDownloadCalls {
    private var calls: [String] = []
    func record(_ messageID: String, _ attachmentID: String) { calls.append("\(messageID):\(attachmentID)") }
    func snapshot() -> [String] { calls }
}
#endif
