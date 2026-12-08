#if os(iOS)
import CoreData
import SwiftUI
import UIKit

/// The sheet one Developer Tools action runs in (`MessageDeveloperToolsViewModel`): a source
/// view, or an export's warning, progress and share step. Closing it removes every file it
/// wrote.
struct MessageDeveloperToolsSheet: View {
    @StateObject private var model: MessageDeveloperToolsViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var sharedFile: SharedFile?

    init(request: MessageDeveloperToolsRequest, context: NSManagedObjectContext) {
        _model = StateObject(wrappedValue: MessageDeveloperToolsViewModel(request: request, context: context))
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(model.request.action.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .onAppear { model.start() }
        .onDisappear { model.cleanUp() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .confirmExport:
            exportWarning
        case .working(let message):
            ProgressView(message)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .source(let document):
            SourceCodeViewer(
                text: document.text,
                fullText: document.fullText,
                language: document.language,
                shareURL: document.shareURL,
                note: document.note
            )
        case .exported(let file):
            exportedFile(file)
        case .failed(let message):
            ContentUnavailableView(
                "Couldn’t Complete",
                systemImage: "exclamationmark.triangle",
                description: Text(message)
            )
        }
    }

    private var exportWarning: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SwiftUI.Label("This export contains email content", systemImage: "exclamationmark.shield")
                    .font(.headline)
                Text(MessageDeveloperToolsCopy.exportWarning)
                    .font(.body)
                if model.request.action == .exportDebugReport {
                    Button {
                        model.confirmExport(redacted: false, colorScheme: colorScheme)
                    } label: {
                        Text("Export Full Report").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Button {
                        model.confirmExport(redacted: true, colorScheme: colorScheme)
                    } label: {
                        Text("Export Redacted Report").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Text(MessageDeveloperToolsCopy.redactionExplanation)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        model.confirmExport(redacted: false, colorScheme: colorScheme)
                    } label: {
                        Text("Export Original Message").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding()
        }
    }

    private func exportedFile(_ file: MessageDeveloperToolsViewModel.ExportedFile) -> some View {
        VStack(spacing: 16) {
            Image(systemName: file.url.pathExtension == "zip" ? "shippingbox" : "envelope")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(file.url.lastPathComponent)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(ByteCountFormatter.string(fromByteCount: Int64(file.byteCount), countStyle: .file))
                .foregroundStyle(.secondary)
            Text(file.summary)
                .font(.footnote)
                .multilineTextAlignment(.center)
            Button {
                sharedFile = SharedFile(url: file.url)
            } label: {
                SwiftUI.Label("Share…", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Text("The file is removed from this device when you close this screen.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $sharedFile) { shared in
            ActivityShareSheet(items: [shared.url])
                .presentationDetents([.medium, .large])
        }
    }
}

/// The text the tools show before anything leaves the device.
enum MessageDeveloperToolsCopy {
    static let exportWarning = """
        The file holds this email as it was delivered: its sender, recipients, subject, body, \
        links and attachments. Share it only with people or tools you trust with that email. \
        Nothing is uploaded automatically; the file goes only where you send it, and no sign-in \
        token or credential is ever included.
        """
    static let redactionExplanation = """
        The redacted report masks text, addresses, URLs and header values, and leaves out the \
        original message and the screenshot. Its HTML structure and CSS are kept, so most \
        rendering problems can still be diagnosed.
        """
    static let shareSourceWarning = """
        This file holds the email's content. Share it only with people or tools you trust with it.
        """
    static let copySourceWarning = """
        The whole source, with the email's content, goes on the pasteboard, where other apps on \
        this device can read it. It stays on this device and is cleared after an hour.
        """
}

/// A file handed to the share sheet, identified by its URL.
struct SharedFile: Identifiable {
    let url: URL
    var id: URL { url }
}

/// `UIActivityViewController` for files the user has already been warned about.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
