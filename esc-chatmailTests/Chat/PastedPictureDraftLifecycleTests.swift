#if os(iOS)
import XCTest
import SwiftUI
import UIKit
import CoreData
@testable import esc_chatmail

@MainActor private struct MountedPastedPicturePicker: View {
    let model: ChatViewModel
    @ObservedObject var state: ChatComposerState
    var body: some View {
        AttachmentPicker(attachments: $state.attachments, isProcessing: $state.isProcessingAttachments,
                         fileDrop: $state.pendingFileDrop, rowWriter: state.attachmentRowWriter)
            .onAppear { model.composerDidAppear() }
            .onDisappear { model.composerDidDisappear() }
    }
}

@MainActor final class PastedPictureDraftLifecycleTests: XCTestCase {
    func testMountedPaste_importsAndRehydratesOriginalDraft() async throws {
        try await exerciseLifecycle(switchChat: false, reopenBeforeDelivery: false)
    }

    func testWithdrawnPaste_importsOriginalDraftWithoutTouchingOtherChat() async throws {
        try await exerciseLifecycle(switchChat: true, reopenBeforeDelivery: false)
    }

    func testReopenedPaste_reachesCurrentOriginalDraftAndKeepsItsText() async throws {
        try await exerciseLifecycle(switchChat: true, reopenBeforeDelivery: true)
    }

    func testQuitWaitsUntilPreparedPictureIsSaved() async throws {
        try await exerciseLifecycle(switchChat: true, reopenBeforeDelivery: true, checkQuit: true)
    }

    func testReopenedThenWithdrawnPaste_retainsLatestDraftOwnerUntilDelivery() async throws {
        try await exerciseLifecycle(switchChat: true, reopenBeforeDelivery: true, withdrawReopened: true)
    }

    private func exerciseLifecycle(
        switchChat: Bool, reopenBeforeDelivery: Bool, checkQuit: Bool = false, withdrawReopened: Bool = false
    ) async throws {
        let stack = TestCoreDataStack(automaticallyMergesChanges: true, storeKind: .sqlite)
        let core = CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
        let token = MockTokenManager(), keychain = MockKeychainService()
        let defaults = UserDefaults(suiteName: "PastedPictureDraftLifecycleTests.\(UUID().uuidString)")!
        let auth = AuthSession(tokenManagerProvider: { token }, keychainService: keychain, userDefaults: defaults,
                               clearConversationCaches: {}, cleanupDownloads: {}, resetCoreDataStore: {}, clearAttachmentCache: {})
        auth.isAuthenticated = true
        auth.userEmail = "fixture@example.invalid"
        let deps = Dependencies(coreDataStack: core, keychainService: keychain, authSession: auth, tokenManager: token,
                                gmailAPIClient: GmailAPIClient(tokenManager: token, session: StubURLProtocol.makeSession()),
                                contactsResolver: NobodyContactsResolver())
        let context = deps.viewContext
        let aConversation = ConversationBuilder().withDisplayName("A").visible().recentlyActive().build(in: context)
        let bConversation = ConversationBuilder().withDisplayName("B").visible().recentlyActive().build(in: context)
        try context.save()
        let directory = ChatReplyComposerDirectory()
        let a = ChatViewModel(conversation: aConversation, chatDependencies: deps.makeChatDependencies(), composerDirectory: directory)
        let b = ChatViewModel(conversation: bConversation, chatDependencies: deps.makeChatDependencies(), composerDirectory: directory)
        a.replyText = "Original draft"
        b.replyText = "Other draft"
        func view(_ model: ChatViewModel) -> AnyView {
            AnyView(MountedPastedPicturePicker(model: model, state: model.composerState)
                .environment(\.managedObjectContext, context).id(ObjectIdentifier(model)))
        }
        let host = try mountInTestWindow(view(a))
        defer { host.view.window?.isHidden = true; host.view.window?.rootViewController = nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 20)).pngData { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 30, height: 20))
        }
        let file = try PastedImageFile.write(png, fileExtension: "png", in: folder)
        try await Task.sleep(for: .milliseconds(100))
        a.beginPastedPicturePreparation()
        var quitFinished = false
        let quit: Task<Void, Never>? = checkQuit ? Task { @MainActor in
            await directory.draftWriteTracker.waitUntilIdle()
            quitFinished = true
        } : nil
        if switchChat {
            host.rootView = view(b)
            host.view.setNeedsLayout(); host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
        }
        var currentA: ChatViewModel?
        weak var withdrawnA: ChatViewModel?
        if reopenBeforeDelivery {
            let reopened = ChatViewModel(conversation: aConversation, chatDependencies: deps.makeChatDependencies(), composerDirectory: directory)
            reopened.replyText = "Newer draft"
            currentA = reopened
            if !withdrawReopened {
                host.rootView = view(reopened)
                host.view.setNeedsLayout(); host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(180))
            }
            XCTAssertTrue(reopened.composerState.isPreparingPastedPictures)
            if withdrawReopened {
                withdrawnA = reopened
                currentA = nil
                reopened.composerDidDisappear()
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        if withdrawReopened { XCTAssertNotNil(withdrawnA) }
        let registry = AttachmentAccountWorkRegistry()
        var accepted = false
        let operation = try XCTUnwrap(registry.startOperation { generation in
            accepted = await a.importPreparedPastedImages([file], generation: generation)
        })
        await operation.value
        if checkQuit {
            XCTAssertTrue(directory.draftWriteTracker.hasOutstandingWrites)
            XCTAssertFalse(quitFinished)
        }
        a.endPastedPicturePreparation()
        await quit?.value
        if checkQuit { XCTAssertTrue(quitFinished) }
        XCTAssertTrue(accepted)
        XCTAssertFalse(currentA?.composerState.isPreparingPastedPictures ?? false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        await a.saveReplyDraft()
        await b.saveReplyDraft()
        let store = ChatReplyDraftStore(context: context)
        let storedA = try store.load(conversationID: aConversation.id)?.1 ?? []
        let storedB = try store.load(conversationID: bConversation.id)?.1 ?? []
        defer {
            for attachment in storedA {
                AttachmentPaths.deleteFile(at: attachment.localURL)
                AttachmentPaths.deleteFile(at: attachment.previewURL)
            }
        }
        XCTAssertEqual(storedA.count, 1)
        if reopenBeforeDelivery {
            XCTAssertEqual(try store.load(conversationID: aConversation.id)?.0.text, "Newer draft")
        }
        XCTAssertTrue(storedB.isEmpty)
        let freshA = ChatViewModel(conversation: aConversation, chatDependencies: deps.makeChatDependencies(), composerDirectory: directory)
        XCTAssertEqual(freshA.composerState.attachments.count, 1)
        XCTAssertNil(a.composerState.pendingFileDrop)
        XCTAssertNil(b.composerState.pendingFileDrop)
    }
}
#endif
