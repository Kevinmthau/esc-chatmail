import SwiftUI
import PhotosUI
import CoreData

private struct ComposePendingAttachmentWrite {
    var originalPath: String?
    var previewPath: String?
}

/// Message-style input bar with attachment buttons, text field, and send button
struct ComposeInputBar: View {
    enum Style {
        case standard
        case iMessage
    }

    @ObservedObject var viewModel: ComposeViewModel
    var focusedField: FocusState<ComposeView.FocusField?>.Binding
    let bodyFocusBridge: ReplyFieldFocusBridge
    let onSendSuccess: () -> Void
    let onCancel: () -> Void
    let style: Style

    @Environment(\.managedObjectContext) private var viewContext
    @State private var showPhotoPicker = false
    @State private var showDocumentPicker = false
    @State private var showAttachmentOptions = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var photoProcessingTask: Task<Void, Never>?
    @State private var documentProcessingTask: Task<Void, Never>?
    @State private var photoProcessingID: UUID?
    @State private var documentProcessingID = UUID()

    private var iMessageButtonBackground: Color {
        Color.systemGray6
    }

    private var iMessageBorderColor: Color {
        Color.gray.opacity(0.2)
    }

    private var iMessageFieldBackground: Color {
        Color.systemGray6
    }

    private var hasTypedContent: Bool {
        !viewModel.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !viewModel.attachments.isEmpty
    }

    init(
        viewModel: ComposeViewModel,
        focusedField: FocusState<ComposeView.FocusField?>.Binding,
        bodyFocusBridge: ReplyFieldFocusBridge,
        onSendSuccess: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        style: Style = .standard
    ) {
        self.viewModel = viewModel
        self.focusedField = focusedField
        self.bodyFocusBridge = bodyFocusBridge
        self.onSendSuccess = onSendSuccess
        self.onCancel = onCancel
        self.style = style
    }

    var body: some View {
        VStack(spacing: 0) {
            if !viewModel.attachments.isEmpty {
                AttachmentPreviewStrip(attachments: viewModel.attachments) { attachment in
                    DraftAttachmentThumbnail(attachment: attachment) {
                        viewModel.removeAttachment(attachment)
                    }
                }
            }

            Rectangle()
                .fill(iMessageBorderColor)
                .frame(height: 0.75)

            HStack(alignment: .bottom, spacing: style == .iMessage ? 10 : 12) {
                if style == .iMessage {
                    iMessageAttachmentButton
                } else {
                    standardAttachmentButtons
                }

                #if os(macOS)
                if style == .iMessage {
                    macMessageField
                } else {
                    placeholderTextField
                }
                #else
                placeholderTextField
                #endif

                if style == .iMessage && !hasTypedContent && !viewModel.isSending {
                    Image(systemName: "mic")
                        .font(.system(size: 32, weight: .regular))
                        .foregroundColor(.secondary)
                        .frame(width: 34, height: 38)
                } else {
                    SendButton(isEnabled: viewModel.canSend, isSending: viewModel.isSending, action: send)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, style == .iMessage ? 10 : 8)
            .padding(.bottom, style == .iMessage ? 10 : 8)
            .background(Color.systemBackground)
        }
        .disabled(viewModel.isSending)
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 10,
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { oldValue, newValue in
            guard !newValue.isEmpty else { return }
            photoProcessingTask?.cancel()
            let processingID = UUID()
            photoProcessingID = processingID
            viewModel.setAttachmentImportInProgress(true, id: processingID)
            photoProcessingTask = AttachmentAccountWorkRegistry.shared.startDetachedOperation { generation in
                await processPhotoSelections(
                    newValue,
                    generation: generation
                )
                await finishPhotoProcessing(processingID: processingID)
            }
            if photoProcessingTask == nil {
                finishPhotoProcessing(processingID: processingID)
            }
        }
        .onDisappear {
            photoProcessingTask?.cancel()
            documentProcessingTask?.cancel()
        }
        .documentAttachmentPicker(
            isPresented: $showDocumentPicker,
            attachments: Binding(
                get: { viewModel.attachmentManager.attachments },
                set: { viewModel.attachmentManager.attachments = $0 }
            ),
            onProcessingChanged: { isProcessing in
                viewModel.setAttachmentImportInProgress(
                    isProcessing,
                    id: documentProcessingID
                )
            },
            onOperationChanged: { documentProcessingTask = $0 },
            onImportFailures: { failures in
                if let message = DraftAttachmentImport.failureMessage(failures) {
                    viewModel.errorAlert = ComposeErrorAlert(message: message)
                }
            }
        )
        // A file dropped on the Mac's sheet is imported when it arrives, or, where an import
        // is running then, when that one ends (`importPendingFileDropIfIdle`). `initial`, for
        // a drop taken before this bar was on screen to hear of it.
        .onChange(of: viewModel.pendingFileDrop, initial: true) { _, _ in
            importPendingFileDropIfIdle()
        }
        .onChange(of: viewModel.isImportingAttachments) { _, _ in
            importPendingFileDropIfIdle()
        }
        .confirmationDialog("Add Attachment", isPresented: $showAttachmentOptions) {
            Button("Photo Library") {
                showPhotoPicker = true
            }
            Button("Browse Files") {
                showDocumentPicker = true
            }
            Button("Cancel", role: .cancel) { }
        }
    }

    private var placeholderTextField: some View {
        PlaceholderTextField(
            text: $viewModel.body,
            placeholder: MessageFieldPolicy.placeholder,
            lineLimit: style == .iMessage ? 1...4 : 1...5,
            cornerRadius: style == .iMessage ? 24 : 18,
            backgroundColor: style == .iMessage ? iMessageFieldBackground : Color.systemGray6,
            // The system's body size in both styles, as iMessage's: 17 points on the
            // iPhone at the default text size, with Dynamic Type beyond it, and 13 on
            // the Mac, the chat's reply field's size (Kevin, 2026-12-01: New Message's
            // fixed 18 read too large).
            textFont: .body,
            horizontalPadding: style == .iMessage ? 16 : 12,
            verticalPadding: style == .iMessage ? 10 : 8,
            minHeight: style == .iMessage ? 46 : nil
        )
        .focused(focusedField, equals: .body)
    }

    #if os(macOS)
    private var macMessageField: some View {
        ZStack(alignment: .leading) {
            if viewModel.body.isEmpty {
                Text(MessageFieldPolicy.placeholder)
                    .font(.body)
                    .foregroundStyle(Color.placeholderText)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            MacReplyTextField(
                text: $viewModel.body,
                fontSize: ChatComposerMetrics.mac.fontSize,
                maximumLineCount: 4,
                accessibilityLabel: MessageFieldPolicy.placeholder,
                focusBridge: bodyFocusBridge,
                canSend: viewModel.canSend(body:),
                onSend: send,
                onCancel: onCancel,
                use: .newMessage(
                    focusRecipient: { focusedField.wrappedValue = .recipient },
                    synchronizeRecipient: { text in
                        if viewModel.recipientInput != text { viewModel.recipientInput = text }
                    }
                ),
                isEditable: !viewModel.isSending
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 46)
        .background(iMessageFieldBackground, in: RoundedRectangle(cornerRadius: 24))
        .contentShape(Rectangle())
        .onTapGesture { bodyFocusBridge.requestFocus(true) }
    }
    #endif

    private func send() {
        bodyFocusBridge.commitPendingInput()
        Task {
            if await viewModel.send() {
                onSendSuccess()
            }
        }
    }

    /// Starts on the sheet's pending drop unless an import is running
    /// (`DraftFileDropPolicy.startsImport`), and is asked again when that import ends. The
    /// chat's picker does the same (`AttachmentPicker`), for the same reason: the sheet told
    /// AppKit the drop was taken, so the files did not slide back, and a request cleared
    /// without being imported is files that were taken and never attached.
    ///
    /// The request is cleared before the import starts, so a view update between the two
    /// cannot start it again.
    private func importPendingFileDropIfIdle() {
        guard DraftFileDropPolicy.startsImport(
            hasPendingDrop: viewModel.pendingFileDrop != nil,
            isProcessingAttachments: viewModel.isImportingAttachments
        ), let drop = viewModel.pendingFileDrop else { return }
        viewModel.pendingFileDrop = nil
        importDroppedFiles(drop)
    }

    /// Imports the files of a drop as the Files picker imports its own, and names the files
    /// the drop could not take in the sheet's alert.
    private func importDroppedFiles(_ drop: DraftFileDrop) {
        let unsupported = DraftFileDropPolicy.failures(forUnsupportedFilenames: drop.unsupportedFilenames)
        if let message = DraftAttachmentImport.failureMessage(unsupported) {
            viewModel.errorAlert = ComposeErrorAlert(message: message)
        }
        guard !drop.fileURLs.isEmpty else {
            PastedImageFile.remove(drop.temporaryFiles)
            return
        }
        DocumentAttachmentImporter(
            attachments: Binding(
                get: { viewModel.attachmentManager.attachments },
                set: { viewModel.attachmentManager.attachments = $0 }
            ),
            viewContext: viewContext,
            onProcessingChanged: { isProcessing in
                viewModel.setAttachmentImportInProgress(isProcessing, id: documentProcessingID)
                // Whoever imports a request removes the files written only to carry it
                // (`DraftFileDrop.temporaryFiles`). The sheet is given none today.
                if !isProcessing {
                    PastedImageFile.remove(drop.temporaryFiles)
                }
            },
            onOperationChanged: { documentProcessingTask = $0 },
            onImportFailures: { failures in
                // With the lines for this drop's unsupported files, so the alert that names
                // them is not replaced by one that names only its failed imports.
                if let message = DraftAttachmentImport.failureMessage(unsupported + failures) {
                    viewModel.errorAlert = ComposeErrorAlert(message: message)
                }
            },
            // A dropped file opens no security scope in the sandbox; the pickers' files do.
            securityScope: .ifOffered
        )
        .importDocuments(at: drop.fileURLs)
    }

    @ViewBuilder
    private var standardAttachmentButtons: some View {
        Button(action: { showPhotoPicker = true }) {
            Image(systemName: "photo")
                .font(.system(size: 20))
                .foregroundColor(.blue)
        }
        .disabled(viewModel.isImportingAttachments || viewModel.isSending)
        .accessibilityLabel("Attach photo")

        Button(action: { showDocumentPicker = true }) {
            Image(systemName: "paperclip")
                .font(.system(size: 20))
                .foregroundColor(.blue)
        }
        .disabled(viewModel.isImportingAttachments || viewModel.isSending)
        .accessibilityLabel("Attach document")
    }

    @ViewBuilder
    private var iMessageAttachmentButton: some View {
        Button {
            showAttachmentOptions = true
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .regular))
                .foregroundColor(.primary)
                .frame(width: 38, height: 38)
                .background(
                    Circle()
                        .fill(iMessageButtonBackground)
                        .overlay(
                            Circle()
                                .strokeBorder(iMessageBorderColor, lineWidth: 0.6)
                        )
                )
        }
        .disabled(viewModel.isImportingAttachments || viewModel.isSending)
        .accessibilityLabel("Add attachment")
    }

    private nonisolated func processPhotoSelections(
        _ items: [PhotosPickerItem],
        generation: AttachmentAccountWorkGeneration
    ) async {
        guard !items.isEmpty, generation.isActive else { return }

        let placeholderIds = await MainActor.run { () -> [String] in
            guard generation.isActive else { return [] }
            return items.enumerated().map { index, _ in
                let localId = "local_\(UUID().uuidString)"
                let attachment = Attachment(context: viewContext)
                attachment.id = localId
                attachment.filename = "photo_\(Int(Date().timeIntervalSince1970))_\(index).jpg"
                attachment.mimeType = "image/jpeg"
                attachment.stateRaw = Attachment.State.queued.rawValue
                viewModel.addAttachment(attachment)
                return localId
            }
        }
        var pendingWrites = Dictionary(
            uniqueKeysWithValues: placeholderIds.map {
                ($0, ComposePendingAttachmentWrite())
            }
        )

        var failures: [String] = []
        photoLoop: for (index, pair) in zip(items, placeholderIds).enumerated() {
            let (item, localId) = pair
            guard generation.isActive else { break }
            let filename = "Photo \(index + 1)"
            let prepared: DraftAttachmentImport.PreparedImage
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw DraftAttachmentImport.ImportError.unreadable(filename: filename)
                }
                guard generation.isActive else { break }
                let existingBytes = await MainActor.run {
                    DraftAttachmentImport.totalByteCount(viewModel.attachments.map(\.byteSize))
                }
                prepared = try DraftAttachmentImport.prepareImage(
                    data: data, filename: filename, existingByteCount: existingBytes
                )
            } catch {
                if generation.isActive { failures.append("\(filename): \(error.localizedDescription)") }
                await removeAttachmentPlaceholder(localId: localId)
                pendingWrites.removeValue(forKey: localId)
                continue
            }
            let finalData = prepared.data
            let originalPath = AttachmentPaths.originalPath(idOrUUID: localId, ext: prepared.fileExtension)
            let previewPath = AttachmentPaths.previewPath(idOrUUID: localId)
            pendingWrites[localId]?.originalPath = originalPath

            // Save files
            guard generation.isActive else { break }
            guard AttachmentPaths.saveData(finalData, to: originalPath) else {
                AttachmentPaths.deleteFile(at: originalPath)
                await removeAttachmentPlaceholder(localId: localId)
                pendingWrites.removeValue(forKey: localId)
                failures.append(DraftAttachmentImport.ImportError.cannotSave(filename: filename).localizedDescription)
                continue
            }

            // Generate preview: a clone of the original where it is the original's own bytes
            // (`DraftAttachmentImport.storePreview`). Marked pending before it is written, so a
            // cleanup below covers a write that was cut short.
            pendingWrites[localId]?.previewPath = previewPath
            let savedPreviewPath = DraftAttachmentImport.storePreview(
                of: finalData,
                mimeType: prepared.mimeType,
                originalPath: originalPath,
                previewPath: previewPath
            )
            pendingWrites[localId]?.previewPath = savedPreviewPath

            // Update placeholder attachment with finalized metadata.
            let finalizedPreviewPath = savedPreviewPath
            let didFinalize = await MainActor.run { () -> Bool in
                guard generation.isActive else { return false }
                guard let attachment = viewModel.attachments.first(where: { $0.id == localId }) else {
                    return false
                }

                attachment.filename = prepared.filename(replacingExtensionOf: attachment.filename)
                attachment.mimeType = prepared.mimeType
                attachment.byteSize = Int64(finalData.count)
                attachment.localURL = originalPath
                attachment.previewURL = finalizedPreviewPath

                let persistedSize = AttachmentMetadataBounds.persistedImageDimensions(prepared.size)
                attachment.width = persistedSize.width
                attachment.height = persistedSize.height
                return true
            }
            switch AttachmentImportFinalizationResult.resolve(
                didFinalize: didFinalize,
                generationIsActive: generation.isActive
            ) {
            case .finalized:
                pendingWrites.removeValue(forKey: localId)
            case .placeholderRemoved:
                let write = pendingWrites.removeValue(forKey: localId)
                AttachmentPaths.deleteFile(at: write?.originalPath)
                AttachmentPaths.deleteFile(at: write?.previewPath)
                continue photoLoop
            case .cancelled:
                break photoLoop
            }
        }

        // Cancellation may arrive after placeholders or files were created.
        // Unwind all unresolved artifacts before the registered operation
        // returns so account teardown's drain covers this cleanup as well.
        for (localId, write) in pendingWrites {
            AttachmentPaths.deleteFile(at: write.originalPath)
            AttachmentPaths.deleteFile(at: write.previewPath)
            await removeAttachmentPlaceholder(localId: localId)
        }

        if generation.isActive {
            let errorMessage = DraftAttachmentImport.failureMessage(failures)
            await MainActor.run {
                selectedPhotoItems = []
                if let message = errorMessage {
                    viewModel.errorAlert = ComposeErrorAlert(message: message)
                }
            }
        }
    }

    @MainActor
    private func finishPhotoProcessing(processingID: UUID) {
        viewModel.setAttachmentImportInProgress(false, id: processingID)
        guard photoProcessingID == processingID else { return }
        photoProcessingID = nil
        photoProcessingTask = nil
    }

    @MainActor
    private func removeAttachmentPlaceholder(localId: String) {
        guard let attachment = viewModel.attachments.first(where: { $0.id == localId }) else { return }
        viewModel.removeAttachment(attachment)
    }
}
