import SwiftUI
import CoreData
import Contacts

/// Unified message composition view
/// Consolidates NewMessageComposerView and NewMessageView
struct ComposeView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isPresented) private var isPresented
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var viewModel: ComposeViewModel
    @FocusState private var focusedField: FocusField?

    @State private var recipientRowHeight: CGFloat = 44
    @State private var showingContactPicker = false
    @State private var showingDiscardConfirmation = false
    @State private var iMessageHeaderHeight: CGFloat = 0

    private let presentationStyle: PresentationStyle
    private let onSendConversation: ((ConversationReference) -> Void)?

    private var iMessageCanvasColor: Color {
        Color.systemGroupedBackground
    }

    private var isDarkMode: Bool {
        colorScheme == .dark
    }

    enum FocusField {
        case recipient
        case subject
        case body
    }

    enum PresentationStyle {
        case standard
        case iMessage
    }

    private var usesIMessagePresentation: Bool {
        presentationStyle == .iMessage && viewModel.mode == .newMessage
    }

    @MainActor
    init(
        mode: ComposeViewModel.Mode = .newMessage,
        presentationStyle: PresentationStyle = .standard,
        deps: Dependencies? = nil,
        onSendConversation: ((ConversationReference) -> Void)? = nil
    ) {
        let resolvedDeps = deps ?? Dependencies.shared
        let composeDependencies = resolvedDeps.makeComposeDependencies()
        self.presentationStyle = presentationStyle
        self.onSendConversation = onSendConversation
        _viewModel = StateObject(
            wrappedValue: ComposeViewModel(mode: mode, dependencies: composeDependencies)
        )
    }

    /// The sheet of a stored draft the launch re-opened (`ComposeDraftRestorePolicy`), drawn as
    /// a sheet of its kind is: New Message in the iMessage style, the others standard.
    @MainActor
    init(
        restoring restored: RestoredComposeDraft,
        deps: Dependencies? = nil,
        onSendConversation: ((ConversationReference) -> Void)? = nil
    ) {
        let resolvedDeps = deps ?? Dependencies.shared
        self.presentationStyle = restored.snapshot.kind == .newMessage ? .iMessage : .standard
        self.onSendConversation = onSendConversation
        _viewModel = StateObject(
            wrappedValue: ComposeViewModel(
                mode: ComposeViewModel.mode(restoring: restored),
                dependencies: resolvedDeps.makeComposeDependencies(),
                restoring: restored
            )
        )
    }

    private var recipientSection: RecipientInputSection {
        RecipientInputSection(
            viewModel: viewModel,
            focusedField: $focusedField,
            recipientRowHeight: $recipientRowHeight,
            showSubjectField: viewModel.showSubjectField,
            style: usesIMessagePresentation ? .iMessage : .standard,
            autocompleteTopInset: usesIMessagePresentation ? iMessageHeaderHeight : 0,
            onSelectContact: { contact, selectedEmail in
                let email = selectedEmail ?? contact.primaryEmail
                handleSelectedRecipient(email: email, displayName: contact.displayName)
            },
            // The Mac has no contact picker (`ContactsSheet.supportsContactPicker`), so no button.
            onContactButtonTapped: usesIMessagePresentation && ContactsSheet.supportsContactPicker ? {
                showingContactPicker = true
            } : nil
        )
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                // Main content
                VStack(spacing: 0) {
                    if usesIMessagePresentation {
                        iMessageHeader
                    }

                    recipientSection.body

                    if !usesIMessagePresentation {
                        Divider()
                    }

                    if viewModel.showSubjectField {
                        subjectSection
                        Divider()
                    }

                    if viewModel.isForwardMode && !viewModel.attachments.isEmpty {
                        AttachmentPreviewStrip(attachments: viewModel.attachments) { attachment in
                            VStack(spacing: 4) {
                                DraftAttachmentThumbnail(attachment: attachment) {
                                    viewModel.removeAttachment(attachment)
                                }
                                Text(attachment.filenameValue)
                                    .font(.caption2)
                                    .lineLimit(2)
                                    .frame(width: 76)
                            }
                        }
                    }

                    bodySection

                    Spacer(minLength: 0)

                    if !viewModel.showSubjectField {
                        ComposeInputBar(
                            viewModel: viewModel,
                            focusedField: $focusedField,
                            onSendSuccess: { handleSendSuccess() },
                            style: usesIMessagePresentation ? .iMessage : .standard
                        )
                    }
                }
                .background(
                    usesIMessagePresentation ? iMessageCanvasColor : Color.systemBackground
                )

                // Autocomplete overlay - positioned below recipient row
                recipientSection.autocompleteOverlay
            }
            .accessibilityIdentifier("ComposeViewRoot")
            .disabled(viewModel.isSending)
            .inlineNavigationTitle()
            // A Mac sheet draws no `.principal` item, which left Forward untitled there. The
            // iMessage presentation draws its own title in the content and must get none.
            .macSheetNavigationTitle(usesIMessagePresentation ? nil : viewModel.navigationTitle)
            .toolbar {
                if !usesIMessagePresentation {
                    ToolbarItem(placement: .principal) {
                        Text(viewModel.navigationTitle)
                            .font(.headline)
                    }

                    // Sheet placements, not the bar edges: a Mac sheet draws no toolbar item
                    // placed at those, which left Forward with neither Cancel nor Send.
                    ToolbarItem(placement: .sheetLeadingBarEdge) {
                        Button("Cancel") {
                            cancel()
                        }
                        .disabled(viewModel.isSending)
                    }

                    ToolbarItem(placement: .sheetTrailingBarEdge) {
                        Button("Send") {
                            Task {
                                if await viewModel.send() {
                                    handleSendSuccess()
                                }
                            }
                        }
                        .fontWeight(.semibold)
                        .disabled(!viewModel.canSend)
                        // Without it the Mac presses Send on a bare Return.
                        .macSendKeyboardShortcut()
                    }
                }
            }
        }
        // A file dropped anywhere on the Mac's New Message sheet is attached, as the Files
        // picker would attach it; Forward and a new email, which have no picker, refuse it.
        // The drop view is over the sheet, not behind it as the chat's is: behind, a field
        // with the caret and the Forward sheet's text editor took a dropped file themselves
        // and typed its path (`View.macDraftFileDropOverlay`). Nothing on iOS. The closures
        // read the view model when a drag asks.
        .macDraftFileDropOverlay(
            acceptsFiles: { [viewModel] in
                viewModel.acceptsDroppedFiles
            },
            onDropFiles: { [viewModel] urls in
                viewModel.receiveDroppedFiles(urls)
            }
        )
        // On the Mac always: Escape would otherwise close the sheet by itself and discard the
        // draft unasked (`ComposeCancelPolicy`).
        .interactiveDismissDisabled(
            ComposeCancelPolicy.disablesInteractiveDismiss(platform: .current, isSending: viewModel.isSending)
        )
        .macDiscardDraftConfirmation(isPresented: $showingDiscardConfirmation) {
            discardAndDismiss()
        }
        .onDisappear { viewModel.presentationDidDisappear(isPresented: isPresented) }
        // Saved as the app leaves the foreground, where the system may end it unasked.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { viewModel.scheduleDraftSave() }
        }
        // Gone without the user's discard (a swipe, or a teardown nothing asked for): the
        // stored draft is kept. Cancel discards before it dismisses.
        .onChange(of: isPresented) { _, presented in
            if !presented { viewModel.presentationEnded() }
        }
        .alert(item: $viewModel.errorAlert) { alert in
            Alert(
                title: Text("Error"),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
        .appSheet(isPresented: $showingContactPicker, mac: .sizesItself) {
            ContactsSheet(kind: .contactPicker(
                onContactSelected: { contact in
                    handleContactPickerSelection(contact)
                },
                onCancel: { },
                displayedPropertyKeys: nil
            ))
        }
        .task {
            await viewModel.requestContactsAccess()
        }
        .onAppear {
            viewModel.presentationDidAppear()
            // Setup mode-specific data (forward text, reply recipients, etc.)
            viewModel.setupForMode()
            viewModel.updateForwardedPreviewHTML(isDarkMode: isDarkMode)
        }
        .task {
            // Auto-focus recipient field after a brief, cancellable delay.
            guard await Task.sleepUnlessCancelled(nanoseconds: 100_000_000) else { return } // 0.1 seconds
            focusedField = .recipient
        }
        .onChange(of: isDarkMode) { _, newValue in
            viewModel.updateForwardedPreviewHTML(isDarkMode: newValue)
        }
    }

    @ViewBuilder
    private var iMessageHeader: some View {
        ZStack {
            Text("New Message")
                // The system's title size, as the standard presentation's title and
                // iMessage's: 17 points semibold on the iPhone, 13 bold on the Mac.
                .font(.headline)
                .accessibilityIdentifier("ComposeTitleText")

            HStack {
                Spacer()
                Button {
                    cancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundColor(.primary)
                        .frame(width: 50, height: 50)
                        .background(
                            Circle()
                                .fill(Color.systemGray5)
                        )
                }
                .buttonStyle(.plain)
                // This presentation has no Cancel at the sheet's leading edge for Escape to
                // press, and on the Mac the sheet no longer closes by itself.
                .macCancelKeyboardShortcut()
                .accessibilityLabel("Close")
                .accessibilityIdentifier("ComposeCloseButton")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        iMessageHeaderHeight = geo.size.height
                    }
                    .onChange(of: geo.size.height) { _, newValue in
                        iMessageHeaderHeight = newValue
                    }
            }
        )
    }

    /// Cancel, the close button and, on the Mac, Escape. iOS discards at once; the Mac asks
    /// first when the user's edits would be lost (`ComposeCancelPolicy`).
    private func cancel() {
        switch ComposeCancelPolicy.action(platform: .current, hasUserEdits: viewModel.hasUserEdits) {
        case .discard:
            discardAndDismiss()
        case .confirmDiscard:
            showingDiscardConfirmation = true
        }
    }

    private func discardAndDismiss() {
        viewModel.discard()
        dismiss()
    }

    private func handleContactPickerSelection(_ contact: CNContact) {
        guard let email = contact.emailAddresses.first?.value as String? else { return }
        let displayName = formattedName(for: contact)
        handleSelectedRecipient(email: email, displayName: displayName)
    }

    private func handleSendSuccess() {
        if let conversationReference = viewModel.lastSentConversationReference {
            onSendConversation?(conversationReference)
        }
        dismiss()
    }

    private func formattedName(for contact: CNContact) -> String? {
        let displayName = "\(contact.givenName) \(contact.familyName)".trimmingCharacters(in: .whitespacesAndNewlines)
        return displayName.isEmpty ? nil : displayName
    }

    private func handleSelectedRecipient(email: String, displayName: String?) {
        viewModel.addRecipient(email: email, displayName: displayName)
        viewModel.recipientInput = ""
        viewModel.clearAutocomplete()
    }

    // MARK: - Subject Section

    @ViewBuilder
    private var subjectSection: some View {
        HStack {
            Text("Subject:")
                .foregroundColor(.secondary)
                // Its own width at every text size: squeezed by the field beside it, it wrapped
                // its colon onto a line of its own at the largest sizes.
                .fixedSize()
                .padding(.leading, 16)

            TextField("", text: $viewModel.subject)
                .textFieldStyle(.plain)
                .focused($focusedField, equals: .subject)
                .padding(.trailing, 16)
                .onSubmit {
                    focusedField = .body
                }
        }
        // At least 44 points, taller where a larger text size needs it: at the largest sizes
        // the `.body` field is about 64 points, and a fixed 44 cut the label to "Subje…".
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture {
            focusedField = .subject
        }
    }

    // MARK: - Body Section

    /// What the empty body shows, and the editor's name for VoiceOver and Voice Control.
    private var bodyPlaceholder: String {
        MessageFieldPolicy.composeBodyPlaceholder(isForward: viewModel.isForwardMode)
    }

    @ViewBuilder
    private var bodySection: some View {
        if viewModel.showSubjectField {
            VStack(spacing: 10) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $viewModel.body)
                        .focused($focusedField, equals: .body)
                        .padding(.horizontal, 8)
                        .frame(minHeight: viewModel.isForwardMode ? 120 : nil)
                        .accessibilityLabel(bodyPlaceholder)

                    if viewModel.body.isEmpty {
                        // The editor is named by these words, so the ones drawn here are
                        // hidden from accessibility, as in `PlaceholderTextField`: left in,
                        // VoiceOver read them as text of their own.
                        Text(bodyPlaceholder)
                            .foregroundColor(.gray.opacity(0.5))
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }

                if viewModel.isForwardMode {
                    if viewModel.skippedForwardAttachmentCount > 0 {
                        let count = viewModel.skippedForwardAttachmentCount
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle")
                            Text("\(count) attachment\(count == 1 ? "" : "s") could not be included (not downloaded)")
                        }
                        .font(.caption)
                        .foregroundColor(.orange)
                        .padding(.horizontal, 12)
                    }

                    forwardPreviewSection
                }
            }
        }
    }

    @ViewBuilder
    private var forwardPreviewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Forwarded message")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)

            switch viewModel.forwardedPreview {
            case .html(let previewHTML, let previewIsDarkMode):
                // The appearance the HTML was built for, not the environment's: at a change
                // of appearance the old HTML stays until the new one is built off the main
                // actor, and given the new appearance meanwhile WebKit would reload it on
                // the wrong background, then again (`ForwardedPreviewState.html`).
                BaseEmailWebView(
                    htmlContent: previewHTML,
                    mode: .simplePreview,
                    isDarkMode: previewIsDarkMode,
                    inlineResources: viewModel.forwardedPreviewInlineResources
                )
                    .frame(height: 240)
                    .cornerRadius(10)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.gray.opacity(0.2), lineWidth: 1)
                    )
                    .padding(.horizontal, 12)
            case .preparing:
                // As tall as the preview, so nothing moves when it arrives.
                ProgressView()
                    .accessibilityLabel("Loading the forwarded message")
                    .frame(maxWidth: .infinity)
                    .frame(height: 240)
                    .background(Color.secondarySystemBackground)
                    .cornerRadius(10)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.gray.opacity(0.2), lineWidth: 1)
                    )
                    .padding(.horizontal, 12)
            case .plainText:
                ScrollView {
                    Text(viewModel.forwardedPreviewText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(height: 160)
                .background(Color.secondarySystemBackground)
                .cornerRadius(10)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.gray.opacity(0.2), lineWidth: 1)
                )
                .padding(.horizontal, 12)
            }
        }
    }

}

// MARK: - Preview

#Preview {
    ComposeView(mode: .newMessage)
}
