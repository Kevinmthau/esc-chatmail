#if os(iOS)
import UIKit
import XCTest
@testable import esc_chatmail

/// The background trim (architecture review 2026-11, caching-memory#5, step 3): what it empties,
/// what it keeps, and when its trimmer runs it. Every cache here is the test's own instance, and
/// every notification is posted to the test's own center: posted to the default center it would
/// reach every shared cache in the test host.
@MainActor
final class BackgroundMemoryTrimTests: XCTestCase {
    // MARK: - Trimmer

    /// An entry into the background runs every step, in order.
    ///
    /// Revert-check: `start()` registering no `onBackground` handler (an empty closure) fails it.
    func testTrimmer_onEnteringTheBackground_runsEveryStepInOrder() async throws {
        let center = NotificationCenter()
        let record = StepRecord()
        let trimmer = BackgroundMemoryTrimmer(
            eventSource: AppBackgroundEventSource(notificationCenter: center),
            steps: (0..<3).map { index in { await record.append(index) } }
        )
        trimmer.start()

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        let trim = try XCTUnwrap(trimmer.latestTrim, "The notification started a trim")
        await trim.value
        let values = await record.values
        XCTAssertEqual(values, [0, 1, 2])
    }

    /// A return to the foreground while a step runs skips the steps left: a trim the system
    /// suspended part-way must not finish at the next resume.
    ///
    /// Revert-check: dropping the `lifecycleEpoch == epoch` guard in `trimForBackground` fails it.
    func testTrimmer_returningToTheForegroundMidTrim_skipsTheStepsLeft() async throws {
        let gate = TrimGate()
        let record = StepRecord()
        let trimmer = BackgroundMemoryTrimmer(
            eventSource: AppBackgroundEventSource(notificationCenter: NotificationCenter()),
            steps: [
                {
                    await record.append(0)
                    await gate.markStarted()
                    await gate.waitForRelease()
                },
                { await record.append(1) },
                { await record.append(2) }
            ]
        )

        trimmer.trimForBackground()
        let trim = try XCTUnwrap(trimmer.latestTrim)
        await gate.waitForStart()
        trimmer.appWillEnterForeground()
        await gate.release()
        await trim.value

        let values = await record.values
        XCTAssertEqual(values, [0], "The steps after the return to the foreground did not run")
    }

    /// The foreground notification reaches the trimmer: posted while a step runs, it ends the trim.
    ///
    /// Revert-check: `start()` registering no `onForeground` handler fails it.
    func testTrimmer_theForegroundNotification_endsATrimInProgress() async throws {
        let center = NotificationCenter()
        let gate = TrimGate()
        let record = StepRecord()
        let trimmer = BackgroundMemoryTrimmer(
            eventSource: AppBackgroundEventSource(notificationCenter: center),
            steps: [
                {
                    await record.append(0)
                    await gate.markStarted()
                    await gate.waitForRelease()
                },
                { await record.append(1) }
            ]
        )
        trimmer.start()

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let trim = try XCTUnwrap(trimmer.latestTrim)
        await gate.waitForStart()
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await gate.release()
        await trim.value

        let values = await record.values
        XCTAssertEqual(values, [0])
    }

    // MARK: - The trim

    /// The trim empties each of its four caches and moves no account generation: a generation
    /// captured before it is still current after it.
    ///
    /// Revert-check: removing any one step from `BackgroundMemoryTrim.init` fails that cache's
    /// "loaded again" assertion; a close method in place of `ParsedEmailProvider.clearAll` or
    /// `RenderedMessageCache.trimForBackground` (`closeAccountWorkAndClear`), or
    /// `clearForAccountTransition()` in place of the attachment cache's clear, fails its
    /// generation assertion (each run alone).
    func testTrim_emptiesEachCache_andKeepsEveryAccountGeneration() async throws {
        let attachmentLoads = LoadCounter()
        let imageData = try XCTUnwrap(Self.imageData())
        let attachmentCache = AttachmentCacheActor(loadAttachmentData: { _ in
            await attachmentLoads.increment()
            return imageData
        })
        let imageMemory = NSCache<NSString, PlatformImage>()
        let diskDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackgroundMemoryTrimTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: diskDirectory) }
        let imageCache = EnhancedImageCache(
            memoryCache: imageMemory,
            diskCache: DiskImageCache(cacheDirectory: diskDirectory, startsPeriodicCleanup: false)
        )
        let parses = ParseCounter()
        let parsedEmails = ParsedEmailProvider(parser: { html in
            parses.increment()
            return try EmailDocument.parse(html)
        })
        let renderedMessages = RenderedMessageCache()
        let produced = LoadCounter()
        let trim = BackgroundMemoryTrim(
            attachmentCache: { attachmentCache },
            imageCache: { imageCache },
            parsedEmails: { parsedEmails },
            renderedMessages: { renderedMessages }
        )

        let previewPath = AttachmentPaths.previewPath(messageId: "message-1", attachmentId: "attachment-1")
        for _ in 0..<2 {
            _ = await attachmentCache.loadThumbnail(for: "attachment-1", messageId: "message-1", from: previewPath)
            _ = await Self.parse(parsedEmails)
            _ = await renderedMessages.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await produced.increment()
                return "text"
            }
        }
        imageMemory.setObject(try XCTUnwrap(UIImage(data: imageData)), forKey: "remote-image")
        let attachmentLoadsBefore = await attachmentLoads.value
        let producedBefore = await produced.value
        XCTAssertEqual(attachmentLoadsBefore, 1)
        XCTAssertEqual(parses.value, 1)
        XCTAssertEqual(producedBefore, 1)
        let attachmentCapture = await attachmentCache.captureAccountGeneration()
        let parsedCapture = await parsedEmails.captureAccountGeneration()
        let renderedCapture = await renderedMessages.captureAccountGeneration()
        let attachmentGeneration = try XCTUnwrap(attachmentCapture)
        let parsedGeneration = try XCTUnwrap(parsedCapture)
        let renderedGeneration = try XCTUnwrap(renderedCapture)

        await trim.run()

        XCTAssertNil(imageMemory.object(forKey: "remote-image"), "The remote images' memory tier is empty")
        _ = await attachmentCache.loadThumbnail(for: "attachment-1", messageId: "message-1", from: previewPath)
        _ = await Self.parse(parsedEmails)
        _ = await renderedMessages.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
            await produced.increment()
            return "text"
        }
        let attachmentLoadsAfter = await attachmentLoads.value
        let producedAfter = await produced.value
        XCTAssertEqual(attachmentLoadsAfter, 2, "The preview was loaded again")
        XCTAssertEqual(parses.value, 2, "The email was parsed again")
        XCTAssertEqual(producedAfter, 2, "The artifact was produced again")

        let attachmentCurrent = await attachmentCache.isAccountGenerationCurrent(attachmentGeneration)
        let parsedCurrent = await parsedEmails.isAccountGenerationCurrent(parsedGeneration)
        let renderedCurrent = await renderedMessages.isAccountGenerationCurrent(renderedGeneration)
        XCTAssertTrue(attachmentCurrent)
        XCTAssertTrue(parsedCurrent)
        XCTAssertTrue(renderedCurrent)
    }

    /// Making the trim asks for no cache: each step asks for its own as it runs, so starting the
    /// trimmer at launch (a background task's cold launch included) creates none of the shared
    /// caches, `DiskImageCache.shared`'s directory and sweep among them.
    ///
    /// Revert-check: resolving a cache in `BackgroundMemoryTrim.init` (`let cache =
    /// attachmentCache()` ahead of the steps) fails the first assertion.
    func testTrim_asksForEachCacheOnlyWhenItsStepRuns() async {
        let asked = AskRecord()
        let attachmentCache = AttachmentCacheActor(loadAttachmentData: { _ in nil })
        let diskDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackgroundMemoryTrimTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: diskDirectory) }
        let imageCache = EnhancedImageCache(
            diskCache: DiskImageCache(cacheDirectory: diskDirectory, startsPeriodicCleanup: false)
        )
        let parsedEmails = ParsedEmailProvider()
        let renderedMessages = RenderedMessageCache()

        let trim = BackgroundMemoryTrim(
            attachmentCache: { asked.append("attachments"); return attachmentCache },
            imageCache: { asked.append("images"); return imageCache },
            parsedEmails: { asked.append("parsed"); return parsedEmails },
            renderedMessages: { asked.append("rendered"); return renderedMessages }
        )
        XCTAssertEqual(asked.values, [], "Making the trim asked for no cache")

        await trim.run()

        XCTAssertEqual(asked.values, ["attachments", "images", "parsed", "rendered"])
    }

    /// A rendered-message producer running at the trim still answers its caller, and what it
    /// produced is not stored, so the suspended process keeps no entry.
    ///
    /// Revert-check: `RenderedMessageCache.trimForBackground` calling `clear()`, which cancels
    /// the producers in flight, fails the caller's assertion; storing regardless of
    /// `memoryPurgeGeneration` fails the later request's.
    func testTrim_duringARenderedMessageProducer_answersItsCaller_andStoresNothing() async {
        let renderedMessages = RenderedMessageCache()
        let gate = TrimGate()
        let produced = LoadCounter()
        let owner = Task {
            await renderedMessages.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await produced.increment()
                await gate.markStarted()
                await gate.waitForRelease()
                return "text"
            }
        }
        await gate.waitForStart()

        await renderedMessages.trimForBackground()
        await gate.release()

        let ownerValue = await owner.value
        XCTAssertEqual(ownerValue, "text")
        let later = await renderedMessages.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
            await produced.increment()
            return "later"
        }
        XCTAssertEqual(later, "later", "Nothing begun before the trim was stored")
        let producedCount = await produced.value
        XCTAssertEqual(producedCount, 2)
    }

    // MARK: - Source pins

    /// The app starts the trimmer once, on iOS and outside the unit-test host, where it would
    /// empty the shared caches under the tests.
    ///
    /// Revert-check: moving the `start()` call out of the `!isRunningUnitTests` block, or out of
    /// its `#if os(iOS)`, fails it.
    func testApp_startsTheTrimmer_onIOS_outsideTheUnitTestHost() throws {
        let source = try repositorySource("esc-chatmail/App/esc_chatmailApp.swift")
        let gate = try XCTUnwrap(source.range(of: "if !isRunningUnitTests {"))
        let afterGate = source[gate.upperBound...]
        let iOSBranch = try XCTUnwrap(afterGate.range(of: "#if os(iOS)"))
        let branchEnd = try XCTUnwrap(afterGate[iOSBranch.upperBound...].range(of: "#endif"))
        let branch = afterGate[iOSBranch.upperBound..<branchEnd.lowerBound]
        XCTAssertTrue(branch.contains("BackgroundMemoryTrimmer.shared.start()"))
        XCTAssertEqual(source.components(separatedBy: "BackgroundMemoryTrimmer.shared.start()").count, 2)
    }

    /// The trim is no participant of the account boundary: outside comments, only its own two
    /// files and the app's start name it, so no account transition runs it in place of a drain.
    ///
    /// HONEST SCOPE: a source pin, which a call through another name would pass.
    func testTrim_isNamedOnlyByItsTrimmerAndTheApp() throws {
        let allowed: Set<String> = [
            "esc-chatmail/App/esc_chatmailApp.swift",
            "esc-chatmail/Services/Caching/BackgroundMemoryTrim.swift",
            "esc-chatmail/Services/Caching/BackgroundMemoryTrimmer.swift"
        ]
        var naming: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            let code = try repositorySource(path)
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            if code.contains("BackgroundMemoryTrim") || code.contains(".trimForBackground(") {
                naming.append(path)
            }
        }
        XCTAssertEqual(Set(naming).subtracting(allowed), [], "Only the trimmer and the app run the trim")
    }

    // MARK: - Helpers

    private static func parse(_ provider: ParsedEmailProvider) async -> ParsedEmail? {
        await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "source-1",
            canonicalHTML: "<html><body><p>Hello</p></body></html>"
        )
    }

    private static func imageData() -> Data? {
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: CGSize(width: 2, height: 2)))
        }.pngData()
    }

}

private actor StepRecord {
    private(set) var values: [Int] = []

    func append(_ value: Int) {
        values.append(value)
    }
}

private actor LoadCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

/// Counted inside a parser, which is synchronous and runs on a detached task.
///
/// `@unchecked Sendable`: `lock` guards `count`.
private final class ParseCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

/// Appended to by the trim's cache providers, which are synchronous.
///
/// `@unchecked Sendable`: `lock` guards `names`.
private final class AskRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return names
    }

    func append(_ name: String) {
        lock.lock()
        names.append(name)
        lock.unlock()
    }
}

private actor TrimGate {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitForStart() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitForRelease() async {
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }
}
#endif
