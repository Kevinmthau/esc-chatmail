import XCTest
import CoreData
import Combine
import Contacts
#if os(iOS)
import ContactsUI

private final class SyntheticChosenContactProperty: CNContactProperty {
    private let owner: CNContact
    private let chosen: String
    init(_ owner: CNContact, _ chosen: String) {
        self.owner = owner
        self.chosen = chosen
        super.init()
    }
    required init?(coder: NSCoder) { nil }
    override var contact: CNContact { owner }
    override var key: String { CNContactEmailAddressesKey }
    override var value: Any? { chosen as NSString }
}
#endif
@testable import esc_chatmail

@MainActor
final class ComposeViewModelTests: XCTestCase {
    #if os(iOS)
    func testComposePicker_multiAddressPropertyAddsSelectedMailbox() async {
        let sender = MockOutboundMessageCoordinator()
        let model = makeSyntheticMessageViewModel(coordinator: sender)
        let card = CNMutableContact()
        card.givenName = "Synthetic"
        card.emailAddresses = [CNLabeledValue(label: nil, value: "First@example.com" as NSString),
                               CNLabeledValue(label: nil, value: "Chosen@Example.com" as NSString)]
        var dismissals = 0
        let coordinator = ComposeContactPicker.Coordinator(
            onSelection: { email, name in model.addPickedContact(email: email, displayName: name) }, dismiss: { dismissals += 1 }
        )
        coordinator.contactPicker(CNContactPickerViewController(), didSelect: SyntheticChosenContactProperty(card, "Chosen@Example.com"))
        XCTAssertEqual(model.recipients.map(\.email), ["Chosen@Example.com"])
        XCTAssertEqual(dismissals, 1)
        model.body = "Hello"
        let sent = await model.send()
        XCTAssertTrue(sent)
        guard case .compose(let request)? = sender.lastRequest else { return XCTFail("Missing compose request") }
        XCTAssertEqual(request.recipientEmails, ["Chosen@Example.com"])
    }

    func testComposePicker_callbackAfterPresentationEndsDoesNotAddRecipient() async {
        let model = makeSyntheticMessageViewModel(coordinator: MockOutboundMessageCoordinator())
        let card = CNMutableContact()
        card.emailAddresses = [CNLabeledValue(label: nil, value: "Chosen@Example.com" as NSString)]
        let coordinator = ComposeContactPicker.Coordinator(
            onSelection: { email, name in model.addPickedContact(email: email, displayName: name) }, dismiss: {}
        )
        model.presentationEnded()
        coordinator.contactPicker(CNContactPickerViewController(), didSelect: SyntheticChosenContactProperty(card, "Chosen@Example.com"))
        XCTAssertTrue(model.recipients.isEmpty)
        await model.pendingDraftSave?.value
    }
    #endif
    func testSelectJoinedNameSuggestion_sendsTheDisplayedListedMailbox() async throws {
        let card = CNMutableContact()
        card.familyName = "山田"
        card.givenName = "太郎"
        card.emailAddresses = [CNLabeledValue(label: nil, value: "Chosen@Example.com" as NSString)]
        let coordinator = MockOutboundMessageCoordinator()
        let model = makeSyntheticMessageViewModel(coordinator: coordinator, contacts: [card])
        model.autocompleteService.searchContacts(query: "太郎")
        await model.autocompleteService.pendingSearch?.value
        let suggestion = try XCTUnwrap(model.autocompleteService.autocompleteContacts.first)
        XCTAssertEqual(suggestion.displayName, CNContactFormatter.string(from: card, style: .fullName))
        XCTAssertEqual(suggestion.email, "Chosen@Example.com")
        model.selectContact(suggestion)
        model.body = "Hello"
        let sent = await model.send()
        XCTAssertTrue(sent)
        guard case .compose(let request)? = coordinator.lastRequest else { return XCTFail("Missing compose request") }
        XCTAssertEqual(request.recipientEmails, ["Chosen@Example.com"])
    }
    func testSelectPunctuatedNameSuggestion_sendsSecondListedMailbox() async throws {
        let card = CNMutableContact()
        card.givenName = "Mary-Jane"
        card.emailAddresses = [CNLabeledValue(label: nil, value: "first@example.com" as NSString),
                               CNLabeledValue(label: nil, value: "Second@Example.com" as NSString)]
        let coordinator = MockOutboundMessageCoordinator()
        let model = makeSyntheticMessageViewModel(coordinator: coordinator, contacts: [card])
        model.autocompleteService.searchContacts(query: "Mary-Jane")
        await model.autocompleteService.pendingSearch?.value
        let results = model.autocompleteService.autocompleteContacts
        XCTAssertEqual(results.map(\.email), ["first@example.com", "Second@Example.com"])
        let suggestion = try XCTUnwrap(results.last)
        XCTAssertEqual(suggestion.displayName, CNContactFormatter.string(from: card, style: .fullName))
        model.selectContact(suggestion)
        model.body = "Hello"
        let sent = await model.send()
        XCTAssertTrue(sent)
        guard case .compose(let request)? = coordinator.lastRequest else { return XCTFail("Missing compose request") }
        XCTAssertEqual(request.recipientEmails, ["Second@Example.com"])
    }
    func testSelectSuggestion_addsTheDisplayedSecondAddress() async throws {
        let coordinator = MockOutboundMessageCoordinator()
        let card = CNMutableContact()
        card.givenName = "José"
        card.familyName = "Smith"
        card.emailAddresses = [CNLabeledValue(label: nil, value: "First@example.com" as NSString),
                               CNLabeledValue(label: nil, value: "Second@Example.com" as NSString)]
        let model = makeSyntheticMessageViewModel(coordinator: coordinator, contacts: [card])
        model.recipientInput = "second@"
        model.autocompleteService.searchContacts(query: "second@")
        await model.autocompleteService.pendingSearch?.value
        let suggestion = try XCTUnwrap(model.autocompleteService.autocompleteContacts.first)
        model.selectContact(suggestion)
        XCTAssertEqual(model.recipients.map(\.email), ["Second@Example.com"])
        XCTAssertEqual(model.recipients.first?.displayName, "José Smith")
        XCTAssertEqual(model.recipientInput, "")
        model.body = "Hello"
        let sent = await model.send()
        XCTAssertTrue(sent)
        guard case .compose(let request)? = coordinator.lastRequest else { return XCTFail("Missing compose request") }
        XCTAssertEqual(request.recipientEmails, ["Second@Example.com"])
    }
    func testSelectSuggestion_rejectsOldRowWithoutDiscardingCurrentResults() async throws {
        let alice = CNMutableContact()
        alice.givenName = "Alice"
        alice.emailAddresses = [CNLabeledValue(label: nil, value: "alice@example.com" as NSString)]
        let bob = CNMutableContact()
        bob.givenName = "Bob"
        bob.emailAddresses = [CNLabeledValue(label: nil, value: "bob@example.com" as NSString)]
        let model = makeSyntheticMessageViewModel(coordinator: MockOutboundMessageCoordinator(), contacts: [alice, bob])
        model.autocompleteService.searchContacts(query: "alice")
        await model.autocompleteService.pendingSearch?.value
        let old = try XCTUnwrap(model.autocompleteService.autocompleteContacts.first)
        model.autocompleteService.searchContacts(query: "bob")
        await model.autocompleteService.pendingSearch?.value
        let current = try XCTUnwrap(model.autocompleteService.autocompleteContacts.first)
        model.selectContact(old)
        XCTAssertTrue(model.recipients.isEmpty)
        XCTAssertEqual(model.autocompleteService.autocompleteContacts.map(\.email), ["bob@example.com"])
        model.selectContact(current)
        XCTAssertEqual(model.recipients.map(\.email), ["bob@example.com"])
    }
    private func makeTestAuthSession(userEmail: String? = nil) -> AuthSession {
        let authSession = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(suiteName: "ComposeViewModelTests.\(UUID().uuidString)")!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        authSession.userEmail = userEmail
        return authSession
    }

    private func makeSyntheticMessageViewModel(coordinator: MockOutboundMessageCoordinator, contacts: [CNContact] = []) -> ComposeViewModel {
        let stack = CoreDataStack(persistentContainerForTesting: TestCoreDataStack().persistentContainer)
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(
            coreDataStack: stack,
            keychainService: MockKeychainService(),
            authSession: makeTestAuthSession(),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let base = dependencies.makeComposeDependencies()
        let resolver = ContactsResolver(authorizationStatusProvider: { .authorized }, contactReader: CountingContactStore(contacts: contacts), notificationCenter: NotificationCenter())
        return ComposeViewModel(mode: .newMessage, dependencies: ComposeDependencies(
            storage: base.storage, messaging: base.messaging, makeRecipientManager: base.makeRecipientManager,
            makeContactAutocompleteService: { ContactAutocompleteService(resolver: resolver) },
            makeComposeAttachmentManager: base.makeComposeAttachmentManager, currentAccountEmail: { nil }
        ))
    }

    private func makeDependencies(
        authSession: AuthSession,
        coordinator: MockOutboundMessageCoordinator? = nil
    ) -> Dependencies {
        let tokenManager = MockTokenManager()
        return Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
    }

    func testAddAttachment_forwardsAttachmentManagerChanges() {
        let deps = makeDependencies(authSession: makeTestAuthSession())
        let viewModel = ComposeViewModel(
            mode: .newMessage,
            dependencies: deps.makeComposeDependencies()
        )
        let attachment = deps.viewContext.insertTestObject(Attachment.self)
        attachment.id = "local_\(UUID().uuidString)"
        attachment.filename = "photo.jpg"
        attachment.mimeType = "image/jpeg"
        attachment.stateRaw = Attachment.State.queued.rawValue

        let changeExpectation = expectation(description: "ComposeViewModel emits objectWillChange")
        let cancellable = viewModel.objectWillChange.sink { _ in
            changeExpectation.fulfill()
        }
        defer {
            cancellable.cancel()
            viewModel.attachmentManager.clear()
        }

        viewModel.addAttachment(attachment)

        wait(for: [changeExpectation], timeout: 1.0)
        XCTAssertEqual(viewModel.attachments.count, 1)
        XCTAssertEqual(viewModel.attachments.first?.id, attachment.id)
    }

    func testSetupForMode_forwardCopiesForwardAttachmentSnapshots() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        AttachmentPaths.setupDirectories()

        let regularPath = AttachmentPaths.originalPath(idOrUUID: "forward-regular", ext: "pdf")
        XCTAssertTrue(AttachmentPaths.saveData(Data("regular".utf8), to: regularPath))
        defer { AttachmentPaths.deleteFile(at: regularPath) }

        let forwardModeContext = ComposeForwardModeContext(
            id: "forward-source-message",
            initialSubject: "Fwd: Original Subject",
            forwardedPlainTextBody: "Forwarded body",
            forwardedHTMLBody: "<html><body><p>Forwarded HTML body</p></body></html>",
            forwardedInlineAttachmentInfos: [],
            forwardedRegularAttachments: [
                .init(
                    filename: "report.pdf",
                    mimeType: "application/pdf",
                    byteSize: 91_248,
                    localURL: regularPath,
                    previewURL: nil,
                    width: 0,
                    height: 0,
                    pageCount: 0
                ),
                .init(
                    filename: "missing.pdf",
                    mimeType: "application/pdf",
                    byteSize: 10,
                    localURL: "Attachments/missing.pdf",
                    previewURL: nil,
                    width: 0,
                    height: 0,
                    pageCount: 0
                )
            ]
        )
        let viewModel = ComposeViewModel(
            mode: .forward(forwardModeContext),
            dependencies: deps.makeComposeDependencies()
        )
        defer { viewModel.attachmentManager.clear() }

        viewModel.setupForMode()
        viewModel.setupForMode()

        XCTAssertEqual(viewModel.subject, "Fwd: Original Subject")
        XCTAssertEqual(viewModel.attachments.count, 1)
        XCTAssertEqual(viewModel.attachments.first?.filename, "report.pdf")
        XCTAssertNil(viewModel.attachments.first?.contentId)
        XCTAssertTrue(viewModel.attachmentManager.inlineAttachments.isEmpty)
        XCTAssertEqual(viewModel.skippedForwardAttachmentCount, 1)
    }

    func testUpdateForwardedPreviewHTML_cachesWrappedPreviewAndRefreshesForColorScheme() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let forwardModeContext = ComposeForwardModeContext(
            id: "forward-source-message",
            initialSubject: "Fwd: Original Subject",
            forwardedPlainTextBody: "Forwarded body",
            forwardedHTMLBody: """
            <!DOCTYPE html>
            <html>
            <body><p>Forwarded HTML body</p></body>
            </html>
            """,
            forwardedInlineAttachmentInfos: [],
            forwardedRegularAttachments: []
        )
        let viewModel = ComposeViewModel(
            mode: .forward(forwardModeContext),
            dependencies: deps.makeComposeDependencies()
        )

        viewModel.setupForMode()
        XCTAssertEqual(viewModel.forwardedPreview, .preparing)

        await viewModel.updateForwardedPreviewHTML(isDarkMode: false)?.value
        guard case .html(let lightPreview, isDarkMode: false) = viewModel.forwardedPreview else {
            return XCTFail("Expected the light preview, got \(viewModel.forwardedPreview)")
        }

        XCTAssertTrue(lightPreview.contains("Forwarded HTML body"))
        XCTAssertTrue(lightPreview.contains("background-color: #f2f2f7;"))

        viewModel.body = "Typing should not change the cached forwarded preview"
        XCTAssertNil(viewModel.updateForwardedPreviewHTML(isDarkMode: false))

        XCTAssertEqual(viewModel.forwardedPreview, .html(lightPreview, isDarkMode: false))

        await viewModel.updateForwardedPreviewHTML(isDarkMode: true)?.value
        guard case .html(let darkPreview, isDarkMode: true) = viewModel.forwardedPreview else {
            return XCTFail("Expected the dark preview, got \(viewModel.forwardedPreview)")
        }

        XCTAssertTrue(darkPreview.contains("Forwarded HTML body"))
        XCTAssertTrue(darkPreview.contains("background-color: #1c1c1e;"))
        XCTAssertNotEqual(darkPreview, lightPreview)
        // The note sets no font of its own, so the card uses the reader's fallback instead
        // of the web view's serif. Revert-check: `fallbackTypographyWhenUnset: true` in
        // `ComposeViewModel.buildForwardedPreviewHTML`.
        XCTAssertTrue(lightPreview.contains(OriginalEmailFallbackTypography.systemFontStack))
        #if os(macOS)
        XCTAssertTrue(lightPreview.contains("font-size: 13px;"))
        #endif
        XCTAssertEqual(
            darkPreview,
            HTMLSanitizerService.shared.wrapHTMLForDisplay(
                forwardModeContext.forwardedHTMLBody ?? "",
                isDarkMode: true,
                displayPurpose: .preview,
                fallbackTypographyWhenUnset: true
            )
        )
    }

    /// The sheet's end with nothing of the user's in it stores no draft and deletes the copies
    /// it made, after its last save (`ComposeViewModel.keepStoredDraftAndLetGo`).
    func testForwardSetupCopiesInlineResourcesAndDiscardDeletesOnlyDraftCopies() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        AttachmentPaths.setupDirectories()
        let sourcePath = AttachmentPaths.originalPath(idOrUUID: UUID().uuidString, ext: "png")
        let sourceData = Data([0x89, 0x50, 0x4E, 0x47])
        XCTAssertTrue(AttachmentPaths.saveData(sourceData, to: sourcePath))
        defer { AttachmentPaths.deleteFile(at: sourcePath) }
        let viewModel = ComposeViewModel(
            mode: .forward(.init(
                id: UUID().uuidString,
                initialSubject: "Fwd: Image",
                forwardedPlainTextBody: "Image body",
                forwardedHTMLBody: "<img src=\"cid:logo@example.com\">",
                forwardedInlineAttachmentInfos: [.init(localURL: sourcePath, filename: "logo.png", mimeType: "image/png", contentId: "logo@example.com")],
                forwardedRegularAttachments: [],
                initialRecipientEmails: ["friend@example.com"],
                initialBody: "My note"
            )),
            dependencies: deps.makeComposeDependencies()
        )
        defer { viewModel.discard() }
        XCTAssertFalse(viewModel.canSend)

        viewModel.setupForMode()

        XCTAssertTrue(viewModel.canSend)
        XCTAssertEqual(viewModel.body, "My note")
        let resource = try XCTUnwrap(viewModel.forwardedPreviewInlineResources.first)
        XCTAssertNotEqual(resource.localURL, sourcePath)
        XCTAssertEqual(AttachmentPaths.loadData(from: resource.localURL), sourceData)

        viewModel.presentationDidDisappear(isPresented: true)
        XCTAssertTrue(viewModel.canSend, "A nested picker covering the composer must preserve the draft")
        XCTAssertEqual(AttachmentPaths.loadData(from: resource.localURL), sourceData)

        viewModel.presentationDidDisappear(isPresented: false)
        await viewModel.pendingDraftSave?.value

        XCTAssertNil(AttachmentPaths.loadData(from: resource.localURL))
        XCTAssertEqual(AttachmentPaths.loadData(from: sourcePath), sourceData)
        XCTAssertTrue(viewModel.attachmentManager.inlineAttachments.isEmpty)
        XCTAssertFalse(viewModel.canSend, "A discarded composer cannot submit a previously queued send")
    }

    func testForwardSetupMissingInlineAttachmentBlocksSending() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let viewModel = ComposeViewModel(
            mode: .forward(.init(
                id: UUID().uuidString,
                initialSubject: "Fwd: Image",
                forwardedPlainTextBody: "Image body",
                forwardedHTMLBody: "<img src=\"cid:logo@example.com\">",
                forwardedInlineAttachmentInfos: [.init(localURL: "Attachments/\(UUID().uuidString).png", filename: "logo.png", mimeType: "image/png", contentId: "logo@example.com")],
                forwardedRegularAttachments: [],
                initialRecipientEmails: ["friend@example.com"]
            )),
            dependencies: deps.makeComposeDependencies()
        )

        viewModel.setupForMode()

        XCTAssertFalse(viewModel.canSend)
        XCTAssertNotNil(viewModel.errorAlert)
        XCTAssertTrue(viewModel.attachmentManager.inlineAttachments.isEmpty)
    }

    func testSend_newMessageBuildsParticipantHashOptimisticConversationContext() async {
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let coordinator = MockOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let viewModel = ComposeViewModel(
            mode: .newMessage,
            dependencies: deps.makeComposeDependencies()
        )
        viewModel.addRecipient(email: "Friend@example.com")
        viewModel.body = "Hello"

        let didSend = await viewModel.send()

        XCTAssertTrue(didSend)
        guard case .compose(let request)? = coordinator.lastRequest else {
            return XCTFail("Expected compose request")
        }
        XCTAssertEqual(request.recipientEmails, ["friend@example.com"])
        XCTAssertEqual(
            request.optimisticConversation?.participantHashValue,
            calculateParticipantHash(from: [EmailNormalizer.normalize("Friend@example.com")])
        )
    }

    /// Revert-check: remove the input commit in ComposeViewModel.send.
    func testSend_chipPlusTypedAddress_sendsToBothAndHandsOffTwoChips() async throws {
        let coordinator = MockOutboundMessageCoordinator()
        let viewModel = makeNewMessageViewModel(coordinator: coordinator)
        viewModel.addRecipient(email: "friend@example.com")
        viewModel.recipientInput = "second@example.com"
        viewModel.body = "Hello"

        let sent = await viewModel.send()

        XCTAssertTrue(sent)
        guard case .compose(let request)? = coordinator.lastRequest else { return XCTFail("Missing compose request") }
        XCTAssertEqual(request.recipientEmails, ["friend@example.com", "second@example.com"])
        let handOff = try XCTUnwrap(request.composeDraft)
        XCTAssertEqual(handOff.snapshot.recipients.map(\.email), request.recipientEmails)
        XCTAssertEqual(handOff.snapshot.recipientInput, "")
    }

    /// Revert-check: require a chip in ComposeViewModel.canSend.
    func testCanSend_typedAddressAlone_isTrueAndRequestNamesIt() async {
        let coordinator = MockOutboundMessageCoordinator()
        let viewModel = makeNewMessageViewModel(coordinator: coordinator)
        viewModel.body = "Hello"
        viewModel.recipientInput = "second@example.com"

        XCTAssertTrue(viewModel.canSend)
        let sent = await viewModel.send()
        XCTAssertTrue(sent)
        guard case .compose(let request)? = coordinator.lastRequest else { return XCTFail("Missing compose request") }
        XCTAssertEqual(request.recipientEmails, ["second@example.com"])
    }

    /// Revert-check: ignore an incomplete recipient in ComposeViewModel.canSend.
    func testCanSend_chipPlusNonAddressText_isFalseAndSendMakesNoRequest() async {
        let coordinator = MockOutboundMessageCoordinator()
        let viewModel = makeNewMessageViewModel(coordinator: coordinator)
        viewModel.addRecipient(email: "friend@example.com")
        viewModel.recipientInput = "jo"
        viewModel.body = "Hello"

        XCTAssertFalse(viewModel.canSend)
        let sent = await viewModel.send()
        XCTAssertFalse(sent)
        XCTAssertEqual(coordinator.sendCount, 0)
        XCTAssertEqual(viewModel.recipientInput, "jo")
    }

    /// Revert-check: skip the pending-address commit in ComposeViewModel.addPickedContact.
    func testPickerSelection_keepsATypedAddressAndReplacesAPartialName() {
        let viewModel = makeNewMessageViewModel()
        viewModel.recipientInput = "first@example.com"
        viewModel.addPickedContact(email: "second@example.com", displayName: "Second")
        XCTAssertEqual(viewModel.recipients.map(\.email), ["first@example.com", "second@example.com"])
        XCTAssertEqual(viewModel.recipientInput, "")

        viewModel.recipientInput = "Thi"
        viewModel.addPickedContact(email: "third@example.com", displayName: "Third")
        XCTAssertEqual(viewModel.recipients.last?.email, "third@example.com")
        XCTAssertEqual(viewModel.recipientInput, "")
    }

    /// Revert-check: add the picked spelling without checking the committed recipient identity.
    func testPickerSelection_aliasOfTypedAddress_keepsOneRecipient() {
        for commitOnFocusLoss in [false, true] {
            let viewModel = makeNewMessageViewModel()
            viewModel.recipientInput = "first.last+work@gmail.com"
            if commitOnFocusLoss { viewModel.addRecipientFromInput() }
            viewModel.addPickedContact(email: "firstlast@googlemail.com", displayName: "First")
            XCTAssertEqual(viewModel.recipients.map(\.email), ["first.last+work@gmail.com"])
            XCTAssertEqual(viewModel.recipientInput, "")
        }
    }

    /// Revert-check: allow a focus-loss commit in ComposeViewModel.addRecipientFromInput after discard.
    func testCommit_afterDiscard_keepsTheEndedComposerUntouched() {
        let viewModel = makeNewMessageViewModel()
        viewModel.recipientInput = "first@example.com"
        viewModel.discard()
        viewModel.addRecipientFromInput()
        XCTAssertTrue(viewModel.recipients.isEmpty)
        XCTAssertEqual(viewModel.recipientInput, "first@example.com")
    }

    func testSend_forwardIncludesInlineFilesInCombinedAttachmentBudget() async throws {
        let coordinator = MockOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com"),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        AttachmentPaths.setupDirectories()
        let inlinePath = AttachmentPaths.originalPath(idOrUUID: UUID().uuidString, ext: "png")
        let regularPath = AttachmentPaths.originalPath(idOrUUID: UUID().uuidString, ext: "pdf")
        defer {
            AttachmentPaths.deleteFile(at: inlinePath)
            AttachmentPaths.deleteFile(at: regularPath)
        }
        for path in [inlinePath, regularPath] {
            XCTAssertTrue(AttachmentPaths.saveData(Data(), to: path))
            let file = try FileHandle(forWritingTo: XCTUnwrap(AttachmentPaths.fullURL(for: path)))
            try file.truncate(atOffset: 13 * 1024 * 1024)
            try file.close()
        }
        let viewModel = ComposeViewModel(
            mode: .forward(.init(
                id: "forward-source-message",
                initialSubject: "Fwd: Original Subject",
                forwardedPlainTextBody: "Forwarded body",
                forwardedHTMLBody: "<img src=\"cid:inline@example.com\">",
                forwardedInlineAttachmentInfos: [
                    .init(localURL: inlinePath, filename: "inline.png", mimeType: "image/png", contentId: "inline@example.com")
                ],
                forwardedRegularAttachments: [
                    .init(
                        filename: "report.pdf",
                        mimeType: "application/pdf",
                        byteSize: 0,
                        localURL: regularPath,
                        previewURL: nil,
                        width: 0,
                        height: 0,
                        pageCount: 0
                    )
                ]
            )),
            dependencies: deps.makeComposeDependencies()
        )
        defer { viewModel.attachmentManager.clear() }
        viewModel.setupForMode()
        viewModel.addRecipient(email: "friend@example.com")
        let draftPaths = (viewModel.attachments + viewModel.attachmentManager.inlineAttachments).compactMap(\.localURL)
        defer { draftPaths.forEach { AttachmentPaths.deleteFile(at: $0) } }

        XCTAssertTrue(viewModel.canSend)
        let didSendOverBudget = await viewModel.send()

        XCTAssertFalse(didSendOverBudget)
        XCTAssertNil(coordinator.lastRequest, "Combined attachment size must be checked before submitting the forward")
        XCTAssertFalse(viewModel.isSending)
        XCTAssertEqual(
            viewModel.errorAlert?.message,
            DraftAttachmentImport.ImportError.sizeLimit(filename: "report.pdf").localizedDescription
        )

        // Reducing the regular file to 12 MiB puts the combined total at the 25 MiB limit.
        let copiedAttachment = try XCTUnwrap(viewModel.attachments.first)
        let copiedURL = try XCTUnwrap(AttachmentPaths.fullURL(for: copiedAttachment.localURL))
        let file = try FileHandle(forWritingTo: copiedURL)
        try file.truncate(atOffset: 12 * 1024 * 1024)
        try file.close()

        let didSendWithinBudget = await viewModel.send()

        XCTAssertTrue(didSendWithinBudget)
        XCTAssertNil(viewModel.errorAlert)
        guard case .forward(let request)? = coordinator.lastRequest else {
            return XCTFail("Expected forward request")
        }
        XCTAssertEqual(request.attachments.map(\.info.filename), ["report.pdf"])
        XCTAssertEqual(request.forwardedInlineAttachmentInfos.map(\.contentId), ["inline@example.com"])
        XCTAssertEqual(request.inlineAttachments.count, 1)
    }

    func testForwardRemovingRegularAttachmentAllowsRetryAfterCombinedSizeError() async throws {
        let coordinator = MockOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com"),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        AttachmentPaths.setupDirectories()
        let inlinePath = AttachmentPaths.originalPath(idOrUUID: UUID().uuidString, ext: "png")
        let regularPath = AttachmentPaths.originalPath(idOrUUID: UUID().uuidString, ext: "pdf")
        defer {
            AttachmentPaths.deleteFile(at: inlinePath)
            AttachmentPaths.deleteFile(at: regularPath)
        }
        for path in [inlinePath, regularPath] {
            XCTAssertTrue(AttachmentPaths.saveData(Data(), to: path))
            let file = try FileHandle(forWritingTo: XCTUnwrap(AttachmentPaths.fullURL(for: path)))
            try file.truncate(atOffset: 13 * 1024 * 1024)
            try file.close()
        }
        let viewModel = ComposeViewModel(
            mode: .forward(.init(
                id: UUID().uuidString,
                initialSubject: "Fwd: Files",
                forwardedPlainTextBody: "Forwarded body",
                forwardedHTMLBody: "<img src=\"cid:logo@example.com\">",
                forwardedInlineAttachmentInfos: [.init(localURL: inlinePath, filename: "logo.png", mimeType: "image/png", contentId: "logo@example.com")],
                forwardedRegularAttachments: [.init(filename: "report.pdf", mimeType: "application/pdf", byteSize: 0, localURL: regularPath, previewURL: nil, width: 0, height: 0, pageCount: 0)],
                initialRecipientEmails: ["friend@example.com"]
            )),
            dependencies: deps.makeComposeDependencies()
        )
        viewModel.setupForMode()
        let inlineCopy = try XCTUnwrap(viewModel.forwardedPreviewInlineResources.first)
        defer {
            viewModel.discard()
            AttachmentPaths.deleteFile(at: inlineCopy.localURL)
        }

        let failedSend = await viewModel.send()
        XCTAssertFalse(failedSend)
        let attachment = try XCTUnwrap(viewModel.attachments.first)
        viewModel.removeAttachment(attachment)
        let successfulSend = await viewModel.send()

        XCTAssertTrue(successfulSend)
        guard case .forward(let request)? = coordinator.lastRequest else { return XCTFail("Expected forward request") }
        XCTAssertTrue(request.attachments.isEmpty)
        XCTAssertEqual(request.inlineAttachments.count, 1)
        XCTAssertEqual(request.forwardedInlineAttachmentInfos.first?.localURL, inlineCopy.localURL)
        viewModel.discard()
        XCTAssertNotNil(AttachmentPaths.loadData(from: inlineCopy.localURL), "Successful send handed the file to the optimistic message")
    }

    func testSend_waitsForAttachmentImportFinalizationBeforeInvokingCoordinator() async {
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let coordinator = MockOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let viewModel = ComposeViewModel(
            mode: .newMessage,
            dependencies: deps.makeComposeDependencies()
        )
        viewModel.addRecipient(email: "friend@example.com")
        viewModel.body = "Hello with attachment"

        let attachment = deps.viewContext.insertTestObject(Attachment.self)
        attachment.id = "local_\(UUID().uuidString)"
        attachment.filename = "photo.jpg"
        attachment.mimeType = "image/jpeg"
        attachment.stateRaw = Attachment.State.queued.rawValue
        viewModel.addAttachment(attachment)
        defer { viewModel.attachmentManager.clear() }

        let importID = UUID()
        viewModel.setAttachmentImportInProgress(true, id: importID)

        XCTAssertTrue(viewModel.isImportingAttachments)
        XCTAssertFalse(viewModel.canSend)
        let didSendDuringImport = await viewModel.send()
        XCTAssertFalse(didSendDuringImport)
        XCTAssertNil(coordinator.lastRequest)

        viewModel.setAttachmentImportInProgress(false, id: importID)

        XCTAssertFalse(viewModel.isImportingAttachments)
        XCTAssertFalse(viewModel.canSend, "An unfinished placeholder must remain unsendable")
        let didSendUnfinishedAttachment = await viewModel.send()
        XCTAssertFalse(didSendUnfinishedAttachment)
        XCTAssertNil(coordinator.lastRequest)

        attachment.localURL = AttachmentPaths.originalPath(
            idOrUUID: attachment.id ?? UUID().uuidString,
            ext: "jpg"
        )

        XCTAssertTrue(viewModel.canSend)
        let didSendFinalizedAttachment = await viewModel.send()
        XCTAssertTrue(didSendFinalizedAttachment)
        XCTAssertNotNil(coordinator.lastRequest)
    }

    func testSend_freezesStructuralDraftMutationUntilTransmissionAdmission() async throws {
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let coordinator = MockOutboundMessageCoordinator()
        coordinator.suspendsSend = true
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let viewModel = ComposeViewModel(
            mode: .newMessage,
            dependencies: deps.makeComposeDependencies()
        )
        viewModel.addRecipient(email: "friend@example.com")
        viewModel.body = "Captured body"
        let capturedAttachment = deps.viewContext.insertTestObject(Attachment.self)
        capturedAttachment.id = "local_captured-attachment"
        capturedAttachment.localURL = AttachmentPaths.originalPath(
            idOrUUID: "local_captured-attachment",
            ext: "jpg"
        )
        viewModel.addAttachment(capturedAttachment)
        defer {
            coordinator.resumeSend()
            viewModel.attachmentManager.clear()
        }

        let sendTask = Task { await viewModel.send() }
        await waitUntil { coordinator.lastRequest != nil }

        XCTAssertTrue(viewModel.isSending)
        viewModel.recipientInput = "new@example.com"
        viewModel.addRecipient(email: "new@example.com")
        viewModel.removeRecipient(try XCTUnwrap(viewModel.recipients.first))
        viewModel.removeAttachment(capturedAttachment)
        let laterAttachment = deps.viewContext.insertTestObject(Attachment.self)
        laterAttachment.id = "later-attachment"
        viewModel.addAttachment(laterAttachment)

        XCTAssertEqual(viewModel.recipients.map(\.email), ["friend@example.com"])
        XCTAssertEqual(viewModel.recipientInput, "")
        XCTAssertEqual(viewModel.attachments.map(\.id), ["local_captured-attachment"])

        coordinator.resumeSend()
        let didSend = await sendTask.value
        XCTAssertTrue(didSend)
        XCTAssertFalse(viewModel.isSending)
    }

    func testSendFailurePublishesSingleAlertValue() async {
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let coordinator = MockOutboundMessageCoordinator()
        coordinator.errorToThrow = TestSendError.failed
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let viewModel = ComposeViewModel(
            mode: .newMessage,
            dependencies: deps.makeComposeDependencies()
        )
        viewModel.addRecipient(email: "friend@example.com")
        viewModel.body = "Hello"

        let didSend = await viewModel.send()

        XCTAssertFalse(didSend)
        XCTAssertFalse(viewModel.isSending)
        XCTAssertEqual(viewModel.errorAlert?.message, TestSendError.failed.localizedDescription)
    }

    /// A sheet taken down while it sends, whose send then fails, keeps the user's draft: the
    /// teardown was not the user's discard, and the failed send leaves the text the sheet's.
    ///
    /// Revert-check: drop the `endedDuringSend` branch from `ComposeViewModel.send`'s `defer`
    /// (nothing is saved, and the text is lost).
    func testSheetEndedDuringASend_thatFails_keepsTheDraft() async throws {
        let coordinator = MockOutboundMessageCoordinator()
        coordinator.suspendsSend = true
        coordinator.errorAfterResume = TestSendError.failed
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com"),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        // The draft is written to a store of the test's own, through its own directory, gate and
        // write tracker: only the mock coordinator comes from `deps`.
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let context = stack.makeMainQueueViewContext()
        let base = deps.makeComposeDependencies()
        let viewModel = ComposeViewModel(
            mode: .newMessage,
            dependencies: ComposeDependencies(
                storage: StorageDependencies(
                    viewContext: context,
                    makeBackgroundContext: base.storage.makeBackgroundContext,
                    saveIfNeeded: base.storage.saveIfNeeded,
                    migrationFlags: base.storage.migrationFlags,
                    personCache: base.storage.personCache,
                    profilePhotoResolver: base.storage.profilePhotoResolver
                ),
                messaging: base.messaging,
                makeRecipientManager: base.makeRecipientManager,
                makeContactAutocompleteService: base.makeContactAutocompleteService,
                makeComposeAttachmentManager: {
                    ComposeAttachmentManager(viewContext: context, leaseRegistry: ComposeAttachmentLeaseRegistry())
                },
                currentAccountEmail: { "me@example.com" }
            ),
            draftSerializer: ConversationRollupMutationSerializer(),
            draftWriteTracker: ReplyDraftWriteTracker(),
            sheetDirectory: ComposeSheetDirectory()
        )
        viewModel.presentationDidAppear()
        viewModel.setupForMode()
        viewModel.addRecipient(email: "friend@example.com")
        viewModel.body = "Kept through a failed send"

        let sendTask = Task { await viewModel.send() }
        await waitUntil { coordinator.lastRequest != nil }
        viewModel.presentationDidDisappear(isPresented: false)
        coordinator.resumeSend()
        let didSend = await sendTask.value
        await viewModel.pendingDraftSave?.value

        XCTAssertFalse(didSend)
        let kept = try XCTUnwrap(try ComposeDraftStore(context: stack.makeMainQueueViewContext()).loadNewest())
        XCTAssertEqual(kept.draftID, viewModel.draftID)
        XCTAssertEqual(kept.snapshot.body, "Kept through a failed send")
    }

    func testSuccessfulForwardCannotSubmitASecondQueuedSend() async {
        let coordinator = MockOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com"),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let viewModel = ComposeViewModel(mode: .forward(.init(
            id: "queued-forward", initialSubject: "Fwd: Subject",
            forwardedPlainTextBody: "Original body", forwardedHTMLBody: nil,
            forwardedInlineAttachmentInfos: [], forwardedRegularAttachments: [],
            initialRecipientEmails: ["friend@example.com"]
        )), dependencies: deps.makeComposeDependencies())
        viewModel.setupForMode()

        let firstResult = await viewModel.send()
        let secondResult = await viewModel.send()

        XCTAssertTrue(firstResult)
        XCTAssertFalse(secondResult)
        XCTAssertEqual(coordinator.sendCount, 1)
    }

    // MARK: - User edits

    // `hasUserEdits` is what the Mac asks about before Cancel or Escape discards a draft
    // (`ComposeCancelPolicy`).

    func testHasUserEdits_untouchedNewMessage_isFalse() {
        let viewModel = makeNewMessageViewModel()
        viewModel.setupForMode()

        XCTAssertFalse(viewModel.hasUserEdits)
    }

    /// Revert-check: dropping `body` from `ComposeViewModel.DraftContent` makes this fail.
    func testHasUserEdits_typedBody_isTrue() {
        let viewModel = makeNewMessageViewModel()
        viewModel.setupForMode()

        viewModel.body = "Hello"

        XCTAssertTrue(viewModel.hasUserEdits)
    }

    /// Revert-check: dropping `recipientEmails` from `ComposeViewModel.DraftContent` makes this
    /// fail.
    func testHasUserEdits_addedRecipient_isTrue() {
        let viewModel = makeNewMessageViewModel()
        viewModel.setupForMode()

        viewModel.addRecipient(email: "friend@example.com")

        XCTAssertTrue(viewModel.hasUserEdits)
    }

    /// A half-typed address is not a recipient yet, and is what an autocomplete list hangs
    /// from, which is where a stray Escape is most likely.
    ///
    /// Revert-check: removing the `recipientInput` check from `ComposeViewModel.hasUserEdits`
    /// makes this fail.
    func testHasUserEdits_halfTypedRecipient_isTrue() {
        let viewModel = makeNewMessageViewModel()
        viewModel.setupForMode()

        viewModel.recipientInput = "fri"

        XCTAssertTrue(viewModel.hasUserEdits)
        viewModel.recipientInput = "   "
        XCTAssertFalse(viewModel.hasUserEdits, "whitespace is nothing to lose")
    }

    /// Revert-check: dropping `attachmentIDs` from `ComposeViewModel.DraftContent` makes this
    /// fail.
    func testHasUserEdits_addedAttachment_isTrue() {
        let deps = makeDependencies(authSession: makeTestAuthSession())
        let viewModel = ComposeViewModel(mode: .newMessage, dependencies: deps.makeComposeDependencies())
        viewModel.setupForMode()
        let attachment = deps.viewContext.insertTestObject(Attachment.self)
        attachment.id = "local_\(UUID().uuidString)"
        attachment.filename = "photo.jpg"
        attachment.mimeType = "image/jpeg"
        attachment.stateRaw = Attachment.State.queued.rawValue
        defer { viewModel.attachmentManager.clear() }

        viewModel.addAttachment(attachment)

        XCTAssertTrue(viewModel.hasUserEdits)
    }

    /// A new attachment's Core Data object ID is temporary until its first save and then
    /// changes. That must not read as the user's edit, or an untouched forward that carries
    /// attachments would be asked about as soon as anything saved the context.
    ///
    /// Revert-check: comparing `attachments.map(\.objectID)` in
    /// `ComposeViewModel.currentDraftContent` makes this fail.
    func testHasUserEdits_attachmentObjectIDBecomesPermanent_isFalse() throws {
        let deps = makeDependencies(authSession: makeTestAuthSession())
        let viewModel = ComposeViewModel(mode: .newMessage, dependencies: deps.makeComposeDependencies())
        let attachment = deps.viewContext.insertTestObject(Attachment.self)
        attachment.id = "local_\(UUID().uuidString)"
        attachment.filename = "photo.jpg"
        attachment.mimeType = "image/jpeg"
        attachment.stateRaw = Attachment.State.queued.rawValue
        viewModel.addAttachment(attachment)
        defer { viewModel.attachmentManager.clear() }
        viewModel.setupForMode()
        XCTAssertTrue(attachment.objectID.isTemporaryID)

        try deps.viewContext.obtainPermanentIDs(for: [attachment])

        XCTAssertFalse(attachment.objectID.isTemporaryID)
        XCTAssertFalse(viewModel.hasUserEdits)
    }

    /// A forward opens with a subject, and a recovered one with recipients and a note. None of
    /// that is the user's typing in this sheet, so Cancel there must not ask.
    ///
    /// Revert-check: removing `defer { contentAtSetup = currentDraftContent }` from
    /// `ComposeViewModel.setupForMode` makes this fail.
    func testHasUserEdits_forwardAsOpened_isFalse() {
        let viewModel = makePrefilledForwardViewModel()
        viewModel.setupForMode()

        XCTAssertEqual(viewModel.subject, "Fwd: Subject")
        XCTAssertEqual(viewModel.recipients.map(\.email), ["friend@example.com"])
        XCTAssertFalse(viewModel.hasUserEdits)
    }

    /// Revert-check: dropping `subject` from `ComposeViewModel.DraftContent` makes the first
    /// assertion fail, and dropping `recipientEmails` the second.
    func testHasUserEdits_forwardChangedSubjectOrRemovedRecipient_isTrue() throws {
        let subjectEdited = makePrefilledForwardViewModel()
        subjectEdited.setupForMode()
        subjectEdited.subject = "Fwd: Subject, see below"
        XCTAssertTrue(subjectEdited.hasUserEdits)

        let recipientRemoved = makePrefilledForwardViewModel()
        recipientRemoved.setupForMode()
        recipientRemoved.removeRecipient(try XCTUnwrap(recipientRemoved.recipients.first))
        XCTAssertTrue(recipientRemoved.hasUserEdits)
    }

    // MARK: - Dropped files (the Mac's New Message sheet)

    private let droppedPDF = URL(fileURLWithPath: "/tmp/Report.pdf")
    private let droppedArchive = URL(fileURLWithPath: "/tmp/Everything.zip")

    /// Revert-check: returning false from `ComposeViewModel.receiveDroppedFiles` for every
    /// drop makes this fail.
    func testDroppedFiles_onNewMessage_becomeAPendingRequestForTheInputBar() throws {
        let viewModel = makeNewMessageViewModel()
        XCTAssertTrue(viewModel.acceptsDroppedFiles)

        XCTAssertTrue(viewModel.receiveDroppedFiles([droppedPDF, droppedArchive]))

        let drop = try XCTUnwrap(viewModel.pendingFileDrop)
        XCTAssertEqual(drop.fileURLs, [droppedPDF])
        XCTAssertEqual(drop.unsupportedFilenames, ["Everything.zip"])
    }

    /// Forward has no attachment picker, so it takes no drop. Refusing it is also what keeps
    /// the file's path from being typed into the message.
    ///
    /// Revert-check: passing `showsAttachmentControls: true` in
    /// `ComposeViewModel.allowsDroppedFiles` makes this fail.
    func testDroppedFiles_onForward_areRefused() {
        let viewModel = makePrefilledForwardViewModel()
        viewModel.setupForMode()

        XCTAssertFalse(viewModel.acceptsDroppedFiles)
        XCTAssertFalse(viewModel.receiveDroppedFiles([droppedPDF]))
        XCTAssertNil(viewModel.pendingFileDrop)
    }

    /// The sheet holds one request, and a second would replace it: the first drop's files
    /// were taken from the user and then never attached.
    ///
    /// Revert-check: passing `hasPendingDrop: false` in `ComposeViewModel.receiveDroppedFiles`
    /// makes this fail.
    func testDroppedFiles_whileAnEarlierDropWaits_areRefused_andTheFirstIsKept() throws {
        let viewModel = makeNewMessageViewModel()
        XCTAssertTrue(viewModel.receiveDroppedFiles([droppedPDF]))
        let first = try XCTUnwrap(viewModel.pendingFileDrop)

        XCTAssertFalse(viewModel.acceptsDroppedFiles)
        XCTAssertFalse(viewModel.receiveDroppedFiles([URL(fileURLWithPath: "/tmp/Other.pdf")]))

        XCTAssertEqual(viewModel.pendingFileDrop, first)
    }

    /// Revert-check: passing `isProcessingAttachments: false` in
    /// `ComposeViewModel.receiveDroppedFiles` makes the first refusal fail; passing
    /// `isSending: false` in `ComposeViewModel.allowsDroppedFiles` makes the second fail.
    func testDroppedFiles_duringAnImportOrASend_areRefused() {
        let importing = makeNewMessageViewModel()
        let importID = UUID()
        importing.setAttachmentImportInProgress(true, id: importID)
        XCTAssertFalse(importing.acceptsDroppedFiles)
        XCTAssertFalse(importing.receiveDroppedFiles([droppedPDF]))
        importing.setAttachmentImportInProgress(false, id: importID)
        XCTAssertTrue(importing.acceptsDroppedFiles)

        let sending = makeNewMessageViewModel()
        sending.isSending = true
        XCTAssertFalse(sending.acceptsDroppedFiles)
        XCTAssertFalse(sending.receiveDroppedFiles([droppedPDF]))
        XCTAssertNil(sending.pendingFileDrop)
    }

    /// Revert-check: passing `hasDiscarded: false` in `ComposeViewModel.allowsDroppedFiles`
    /// makes this fail: a file let go over a sheet that is closing would be imported into a
    /// draft that has been thrown away.
    func testDroppedFiles_afterTheSheetWasDiscarded_areRefused() {
        let viewModel = makeNewMessageViewModel()
        viewModel.discard()

        XCTAssertFalse(viewModel.acceptsDroppedFiles)
        XCTAssertFalse(viewModel.receiveDroppedFiles([droppedPDF]))
        XCTAssertNil(viewModel.pendingFileDrop)
    }

    private func makeNewMessageViewModel(coordinator: MockOutboundMessageCoordinator? = nil) -> ComposeViewModel {
        let deps = makeDependencies(authSession: makeTestAuthSession(), coordinator: coordinator)
        return ComposeViewModel(mode: .newMessage, dependencies: deps.makeComposeDependencies())
    }

    private func makePrefilledForwardViewModel() -> ComposeViewModel {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        return ComposeViewModel(mode: .forward(.init(
            id: "prefilled-forward", initialSubject: "Fwd: Subject",
            forwardedPlainTextBody: "Original body", forwardedHTMLBody: nil,
            forwardedInlineAttachmentInfos: [], forwardedRegularAttachments: [],
            initialRecipientEmails: ["friend@example.com"], initialBody: "A note"
        )), dependencies: deps.makeComposeDependencies())
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a main-thread stall longer
    /// than the timeout cannot fail a condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            await Task.yield()
        }
    }
}

@MainActor
final class MockOutboundMessageCoordinator: OutboundMessageCoordinating {
    private let coreDataStack: TestCoreDataStack
    private(set) var lastRequest: OutboundMessageRequest?
    private(set) var sendCount = 0
    var suspendsSend = false
    var errorToThrow: Error?
    /// Thrown once a suspended send is resumed: a send that fails after the sheet has gone.
    var errorAfterResume: Error?
    private var sendContinuation: CheckedContinuation<Void, Never>?

    init() {
        coreDataStack = TestCoreDataStack()
    }

    func send(
        preparing requestBuilder: @escaping @MainActor () async throws -> OutboundMessageRequest,
        reconciliationHooks: OutboundMessageReconciliationHooks,
        onOptimisticMessagePersisted: (@MainActor (OutboundMessageResult) -> Void)?
    ) async throws -> OutboundMessageResult? {
        sendCount += 1
        let request = try await requestBuilder()
        lastRequest = request
        if let errorToThrow {
            throw errorToThrow
        }
        if suspendsSend {
            await withCheckedContinuation { continuation in
                sendContinuation = continuation
            }
        }
        if let errorAfterResume {
            throw errorAfterResume
        }
        let context = coreDataStack.makeMainQueueViewContext()
        let message = context.insertTestObject(Message.self)
        message.id = "optimistic-1"
        try context.obtainPermanentIDs(for: [message])
        let result = OutboundMessageResult(
            optimisticMessageID: message.id,
            optimisticMessageObjectID: message.objectID,
            conversationReference: ConversationReference(
                persistentStoreURI: URL(string: "x-coredata://conversation/123")!
            )
        )
        onOptimisticMessagePersisted?(result)
        return result
    }

    func resumeSend() {
        sendContinuation?.resume()
        sendContinuation = nil
    }
}

private enum TestSendError: LocalizedError {
    case failed

    var errorDescription: String? {
        "Test send failed"
    }
}
