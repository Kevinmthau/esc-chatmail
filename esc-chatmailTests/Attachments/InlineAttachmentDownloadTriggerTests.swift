#if os(iOS)
import XCTest
import SwiftUI
import CoreData
@testable import esc_chatmail

@MainActor
final class InlineAttachmentDownloadTriggerTests: XCTestCase {
    func testNewlyPending_afterOneCompletes_isEmpty() throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let one = AttachmentBuilder().build(in: context)
        let two = AttachmentBuilder().build(in: context)
        XCTAssertTrue(InlineAttachmentDownloadPolicy.newlyPending([two.objectID], after: [one.objectID, two.objectID]).isEmpty)
        XCTAssertEqual(InlineAttachmentDownloadPolicy.newlyPending([one.objectID, two.objectID], after: [one.objectID]), [two.objectID])
    }

    /// Revert-check: starting the whole current list in the trigger's onChange creates a
    /// second registered producer while the original is downloading the remaining attachment.
    func testTrigger_pendingListShrinks_doesNotRestartRemainingDownload() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        AttachmentPaths.setupDirectories()
        let attachments = (0..<2).map { _ in
            let message = MessageBuilder().withId(UUID().uuidString).withAttachments().build(in: context)
            return AttachmentBuilder().withId(UUID().uuidString).withFilename("inline.txt")
                .withMimeType("text/plain").withByteSize(5).queued().forMessage(message).build(in: context)
        }
        try context.save()
        let models = attachments.map { attachment in
            ChatMessageAttachmentModel(objectID: attachment.objectID, attachmentID: attachment.id,
                contentId: "inline", filename: attachment.filename, mimeType: attachment.mimeType,
                stateRaw: attachment.stateRaw, localURL: nil, previewURL: nil, byteSize: 5,
                pageCount: 0, width: 0, height: 0)
        }
        let gate = InlineStepGate()
        let api = MockGmailAPIClient()
        api.getAttachmentOperation = { _, _ in
            await gate.pass()
            return Data("bytes".utf8)
        }
        let downloader = AttachmentDownloader(apiClient: api,
            coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer))
        let deps = Dependencies(attachmentDownloader: downloader)
        func trigger(_ models: [ChatMessageAttachmentModel]) -> AnyView {
            AnyView(InlineAttachmentDownloadTrigger(attachments: models)
                .environmentObject(deps).environment(\.managedObjectContext, context))
        }
        let host = try mountInTestWindow(trigger(models))
        host.view.window?.makeKeyAndVisible()
        try await waitUntil { await gate.count == 1 }
        await gate.releaseNext()
        try await waitUntil { await gate.count == 2 }
        context.refreshAllObjects()
        XCTAssertEqual(attachments[0].state, .downloaded)
        host.rootView = trigger([models[1]])
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        // Give SwiftUI a render turn and the onChange-created task a chance to register.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(AttachmentAccountWorkRegistry.shared.activeOperationCount, 1)
        await gate.releaseNext()
        try await waitUntil { AttachmentAccountWorkRegistry.shared.activeOperationCount == 0 }
        for attachment in attachments {
            if let messageID = attachment.message?.id, let attachmentID = attachment.id {
                AttachmentPaths.deleteFile(at: AttachmentPaths.originalPath(messageId: messageID, attachmentId: attachmentID, ext: "txt"))
                AttachmentPaths.deleteFile(at: AttachmentPaths.previewPath(messageId: messageID, attachmentId: attachmentID))
            }
        }
    }

    func testTrigger_removedMidTransfer_downloadRunsToItsEnd() async throws {
        try await exerciseBatch(closeAdmission: false)
    }

    func testTrigger_accountTransition_doesNotStartNextDownload() async throws {
        try await exerciseBatch(closeAdmission: true)
    }

    private func exerciseBatch(closeAdmission: Bool) async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        AttachmentPaths.setupDirectories()
        let attachments = (0..<2).map { _ in
            let message = MessageBuilder().withId(UUID().uuidString).withAttachments().build(in: context)
            return AttachmentBuilder().withId(UUID().uuidString).withFilename("inline.txt")
                .withMimeType("text/plain").withByteSize(5).queued().forMessage(message).build(in: context)
        }
        try context.save()
        let models = attachments.map { attachment in
            ChatMessageAttachmentModel(objectID: attachment.objectID, attachmentID: attachment.id,
                contentId: "inline", filename: attachment.filename, mimeType: attachment.mimeType,
                stateRaw: attachment.stateRaw, localURL: nil, previewURL: nil, byteSize: 5,
                pageCount: 0, width: 0, height: 0)
        }
        let gate = InlineTransferGate()
        let api = MockGmailAPIClient()
        api.getAttachmentOperation = { _, _ in
            await gate.pass()
            try Task.checkCancellation()
            return Data("bytes".utf8)
        }
        let downloader = AttachmentDownloader(apiClient: api,
            coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer))
        let deps = Dependencies(attachmentDownloader: downloader)
        let host = try mountInTestWindow(AnyView(InlineAttachmentDownloadTrigger(attachments: models)
            .environmentObject(deps).environment(\.managedObjectContext, context)))
        host.view.window?.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await waitUntil { await gate.count == 1 }
        host.rootView = AnyView(Color.clear)
        if closeAdmission {
            let drain = Task { await AttachmentAccountWorkRegistry.shared.cancelAndAwaitAll() }
            try await waitUntil { await gate.cancelled }
            await gate.open()
            await drain.value
            XCTAssertTrue(AttachmentAccountWorkRegistry.shared.reopenAdmission())
        } else {
            await gate.open()
            try await waitUntil { AttachmentAccountWorkRegistry.shared.activeOperationCount == 0 }
        }
        let count = await gate.count
        XCTAssertEqual(count, closeAdmission ? 1 : 2)
        let cancelled = await gate.cancelled
        XCTAssertEqual(cancelled, closeAdmission)
        context.refreshAllObjects()
        if !closeAdmission { XCTAssertTrue(attachments.allSatisfy { $0.state == .downloaded }) }
        for attachment in attachments {
            if let messageID = attachment.message?.id, let attachmentID = attachment.id {
                AttachmentPaths.deleteFile(at: AttachmentPaths.originalPath(messageId: messageID, attachmentId: attachmentID, ext: "txt"))
                AttachmentPaths.deleteFile(at: AttachmentPaths.previewPath(messageId: messageID, attachmentId: attachmentID))
            }
        }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for inline download")
    }
}

private actor InlineStepGate {
    private(set) var count = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func pass() async {
        count += 1
        await withCheckedContinuation { waiters.append($0) }
    }
    func releaseNext() {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }
}

private actor InlineTransferGate {
    private(set) var count = 0
    private var isOpen = false
    private(set) var cancelled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func pass() async {
        count += 1
        if !isOpen {
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiters.append($0) }
            } onCancel: {
                Task { await self.markCancelled() }
            }
        }
    }
    private func markCancelled() { cancelled = true }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
#endif
