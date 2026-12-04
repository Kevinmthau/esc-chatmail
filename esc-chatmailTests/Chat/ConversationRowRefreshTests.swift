import CoreData
import SwiftUI
import XCTest
@testable import esc_chatmail

/// A mounted row whose contact changes from a red photo to initials, with the refresh held
/// at its Contacts lookup. The store, account, address book and photo are all synthetic.
@MainActor
final class ConversationRowRefreshTests: XCTestCase {
    func testContactsBroadcast_reloadHeld_rowKeepsItsLoadedNameAndPhoto() async throws {
        try await exerciseRefresh(hasParticipantHash: true)
    }

    func testContactsBroadcast_rowWithoutParticipantHash_stillReloads() async throws {
        try await exerciseRefresh(hasParticipantHash: false)
    }

    func testContactsBroadcast_cacheHitOnMount_keepsItsDisplayedNameAndPhoto() async throws {
        try await exerciseRefresh(hasParticipantHash: true, preload: true)
    }

    func testContactsBroadcast_closedAccountGeneration_dropsThePreviousNameAndPhoto() async throws {
        try await exerciseRefresh(hasParticipantHash: true, changesAccount: true)
    }

    func testContactsBroadcast_keepsTheNameAndPhotoLastDisplayedFromAnotherCallersLoad() async throws {
        try await exerciseRefresh(hasParticipantHash: true, replacement: .nameAndPhoto)
    }

    func testContactsBroadcast_keepsAnotherCallersNewPhotoWhenTheNameIsUnchanged() async throws {
        try await exerciseRefresh(hasParticipantHash: true, replacement: .photoOnly)
    }

    private enum Replacement {
        case nameAndPhoto, photoOnly
    }

    private struct HostedRow<Content: View>: View {
        @ObservedObject var conversation: Conversation
        let row: (ConversationSnapshot) -> Content
        var body: some View { row(ConversationSnapshot(from: conversation)) }
    }

    private func exerciseRefresh(
        hasParticipantHash: Bool, preload: Bool = false, changesAccount: Bool = false, replacement: Replacement? = nil
    ) async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let person = PersonBuilder().withEmail("friend@example.com").build(in: context)
        let conversation = ConversationBuilder().withParticipant(person).withDisplayName("Stored Title")
            .withSnippet("A note").visible().build(in: context)
        conversation.participantHash = hasParticipantHash ? "p|friend" : nil
        try context.save()
        let contacts = ChangingContact()
        let photos = ProfilePhotoResolver(contactsResolver: contacts)
        let tracker = ParticipantRollupDependencyTracker(notificationCenter: NotificationCenter())
        let loader = ParticipantLoader(
            photoResolver: photos, contactsResolver: contacts, currentUserAliasesProvider: { _, _ in [] },
            prefetchDisplayNames: { _ in }, cachedDisplayNameProvider: { _ in nil },
            rollupDependencyTracker: tracker
        )
        let snapshot = ConversationSnapshot(from: conversation)
        if preload {
            _ = await loader.loadParticipants(
                from: conversation.objectID, in: context, currentUserEmail: "me@example.com",
                participantHash: snapshot.participantHash, fallbackDisplayName: snapshot.displayNameHint,
                participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
            )
        }
        #if os(iOS)
        try enableHostedAccessibility()
        let metrics = ConversationRowMetrics.iOS
        #else
        let metrics = ConversationRowMetrics.mac
        #endif
        let size = CGSize(width: 360, height: 90)
        let row = HostedRow(conversation: conversation) { snapshot in
            ConversationRowView(
                snapshot: snapshot, conversationObjectID: conversation.objectID, conversationContext: context,
                currentUserEmail: "me@example.com", participantLoader: loader, metrics: metrics
            ).frame(width: size.width, height: size.height)
        }
        #if os(iOS)
        let host = try mountInTestWindow(row)
        func waitForName(_ name: String) async {
            let elements = await hostedAccessibilityElements(in: host.view) { elements in
                elements.contains { $0.inputLabels.contains(name) }
            }
            XCTAssertEqual(elements.filter { $0.inputLabels.contains(name) }.count, 1)
        }
        func drawing() -> CGImage? {
            let bounds = host.view.bounds
            let area = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                              width: size.width, height: size.height)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(bounds: area, format: format).image { _ in
                host.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
            }.cgImage
        }
        await waitForName("Original Friend")
        #else
        let host = MacOffscreenHost(window: try makeTestHostWindow(), size: size, rootView: row)
        defer { host.close() }
        func drawing() -> CGImage? {
            let view = host.hostingView
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return bitmap.cgImage
        }
        #endif
        func showsContactPhoto(blue: Bool = false) -> Bool {
            guard let image = drawing() else { return false }
            // Sample the center of the avatar, in points, in a fixed RGBA color space.
            let centerX = metrics.rowLeadingPadding + metrics.unreadIndicatorDiameter
                + metrics.unreadIndicatorToAvatarSpacing + metrics.avatarDiameter / 2
            var rgba = [UInt8](repeating: 0, count: 4)
            rgba.withUnsafeMutableBytes { bytes in
                let bitmap = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                       bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                bitmap?.draw(image, in: CGRect(x: -centerX, y: -size.height / 2, width: size.width, height: size.height))
            }
            return blue ? rgba[2] > 205 && rgba[0] < 50 && rgba[1] < 50
                : rgba[0] > 205 && rgba[1] < 50 && rgba[2] < 50
        }
        try await waitUntil("the original contact photo is drawn") { showsContactPhoto() }
        let nameBeforeReload = replacement == .nameAndPhoto ? "Second Friend" : "Original Friend"
        if let replacement {
            await contacts.useSecondCard(rename: replacement == .nameAndPhoto)
            await photos.clearCache()
            tracker.invalidateAll()
            _ = await loader.loadParticipants(
                from: conversation.objectID, in: context, currentUserEmail: "me@example.com",
                participantHash: snapshot.participantHash, fallbackDisplayName: snapshot.displayNameHint,
                participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
            )
            // The pin redraws the mounted row without changing its participant request.
            conversation.pinned.toggle()
            #if os(iOS)
            await waitForName(nameBeforeReload)
            #endif
            try await waitUntil("the replacement cached photo is drawn") { showsContactPhoto(blue: true) }
        }
        #if os(macOS)
        let original = try XCTUnwrap(drawing()?.dataProvider?.data) as Data
        #endif
        await contacts.holdRefresh()
        if !hasParticipantHash {
            let unrelatedLookup = expectation(description: "A change to another address started this row's refresh")
            unrelatedLookup.isInverted = true
            await contacts.observeHeldLookup { unrelatedLookup.fulfill() }
            PersonDisplayInfoChangeNotification.post(emails: ["other@example.com"])
            await fulfillment(of: [unrelatedLookup], timeout: 0.2)
            await contacts.observeHeldLookup(nil)
        }
        if changesAccount {
            await photos.closeAccountWorkAndClear()
            await photos.reopenAccountWork()
        } else {
            await photos.clearCache()
        }
        tracker.invalidateAll()
        PersonDisplayInfoChangeNotification.postAllChanged()
        defer { Task { await contacts.releaseRefresh() } }
        try await waitUntil("the broadcast reaches the refreshing lookup") { await contacts.isWaiting }
        #if os(iOS)
        await waitForName(changesAccount ? "Stored Title" : nameBeforeReload)
        #else
        let during = try XCTUnwrap(drawing()?.dataProvider?.data) as Data
        XCTAssertEqual(during == original, !changesAccount, "Only a same-account row keeps its displayed data")
        #endif
        XCTAssertEqual(showsContactPhoto(blue: replacement != nil), !changesAccount, "Keep the last drawn photo")

        await contacts.releaseRefresh()
        #if os(iOS)
        await waitForName("Updated Friend")
        #endif
        try await waitUntil("the refreshed avatar replaces the red photo") { !showsContactPhoto(blue: replacement != nil) }
    }

    private func waitUntil(_ description: String, condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            guard .now < deadline else {
                XCTFail("Timed out waiting until " + description)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private actor ChangingContact: ContactsResolving {
        private var holding = false
        private var updated = false
        private var onHeldLookup: (@Sendable () -> Void)?
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var isWaiting: Bool { !waiters.isEmpty }
        // A 4 by 4 opaque red PNG.
        private let redPhoto = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg==")!

        private let bluePhoto = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGNgYPiPhIjiAACOsw/xs6MvMwAAAABJRU5ErkJggg==")!
        private var cardName = "Original Friend"
        private var usesBluePhoto = false
        func useSecondCard(rename: Bool) {
            if rename { cardName = "Second Friend" }
            usesBluePhoto = true
        }

        func holdRefresh() { holding = true }
        func observeHeldLookup(_ observer: (@Sendable () -> Void)?) { onHeldLookup = observer }
        func releaseRefresh() {
            holding = false
            updated = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
        func ensureAuthorization() async throws {}
        func prewarm(emails: [String]) async {}
        func lookup(email: String) async -> ContactMatch? {
            if holding {
                onHeldLookup?()
                await withCheckedContinuation { waiters.append($0) }
            }
            let photo = usesBluePhoto ? bluePhoto : redPhoto
            return ContactMatch(displayName: updated ? "Updated Friend" : cardName, email: email,
                                imageData: updated ? nil : photo, contactIdentifier: "friend")
        }
    }
}
