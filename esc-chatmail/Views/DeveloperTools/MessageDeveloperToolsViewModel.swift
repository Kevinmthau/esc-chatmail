#if os(iOS)
import CoreData
import SwiftUI

/// Runs one Developer Tools action for one message and owns the files it writes.
///
/// A view action loads its source and shows it (`SourceCodeViewer`); an export first asks the
/// user to confirm (`phase == .confirmExport`), then writes its file into a folder of its own
/// (`MessageDebugExportDirectory`) for the share sheet. Nothing is sent anywhere but where the
/// user shares it. `cleanUp()`, called when the sheet goes away, cancels the work and removes
/// the folder.
@MainActor
final class MessageDeveloperToolsViewModel: ObservableObject {
    struct SourceDocument {
        let title: String
        let text: String
        /// What Copy All copies: the whole source, never the cut `text` shown.
        let fullText: String
        let language: SourceLanguage
        /// The file Share hands on: the source as a file, or for the raw message the original bytes.
        let shareURL: URL?
        /// Set where the text shown is shorter than the source (`SourceCodeViewer.maximumDisplayedCharacters`).
        let note: String?
    }

    struct ExportedFile {
        let url: URL
        let byteCount: Int
        let summary: String
    }

    enum Phase {
        case confirmExport
        case working(String)
        case source(SourceDocument)
        case exported(ExportedFile)
        case failed(String)
    }

    @Published private(set) var phase: Phase

    let request: MessageDeveloperToolsRequest
    private let inspector: MessageDebugInspector
    private var folder: URL?
    private var task: Task<Void, Never>?
    /// Set by `cleanUp()`: no folder is made after the sheet has gone.
    private var isClosed = false

    init(request: MessageDeveloperToolsRequest, context: NSManagedObjectContext, inspector: MessageDebugInspector? = nil) {
        self.request = request
        self.inspector = inspector ?? MessageDebugInspector(context: context)
        self.phase = request.action.isExport ? .confirmExport : .working("Loading…")
    }

    func start() {
        guard !request.action.isExport, task == nil else { return }
        run(redacted: false, colorScheme: .light)
    }

    /// The user confirmed an export, in full or redacted.
    func confirmExport(redacted: Bool, colorScheme: ColorScheme) {
        guard task == nil else { return }
        run(redacted: redacted, colorScheme: colorScheme)
    }

    func cleanUp() {
        isClosed = true
        task?.cancel()
        task = nil
        if let folder { MessageDebugExportDirectory.remove(folder) }
        folder = nil
    }

    private func run(redacted: Bool, colorScheme: ColorScheme) {
        guard let messageRequest = inspector.request(for: request.messageObjectID) else {
            phase = .failed(MessageDebugError.messageUnavailable.localizedDescription)
            return
        }
        let action = request.action
        let screenshot = request.screenshotPNG
        let environment = MessageDebugEnvironment.current(colorScheme: colorScheme)
        phase = .working(Self.workingMessage(for: action))
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let folder = try self.exportFolder()
                let outcome = try await self.perform(
                    action,
                    for: messageRequest,
                    redacted: redacted,
                    environment: environment,
                    screenshot: screenshot,
                    folder: folder
                )
                guard !Task.isCancelled else { return }
                self.phase = outcome
            } catch {
                // Quiet only when the sheet closed (its task cancelled). A `CancellationError`
                // from inside the work while the sheet is open (a token refresh retired by a
                // newer one) is a failure to show, or the spinner would stay for good.
                guard !Task.isCancelled, !self.isClosed else { return }
                Log.error("Developer Tools action failed", category: .ui, error: error)
                self.phase = .failed(
                    error is CancellationError
                        ? "The request was interrupted. Close this and try again."
                        : MessageDebugInspector.describe(error)
                )
            }
        }
    }

    private func perform(
        _ action: MessageDeveloperToolsAction,
        for messageRequest: MessageDebugRequest,
        redacted: Bool,
        environment: [String: String],
        screenshot: Data?,
        folder: URL
    ) async throws -> Phase {
        switch action {
        case .viewOriginalHTML:
            let html = try await inspector.originalHTML(for: messageRequest)
            let url = try await Self.write(Data(html.utf8), named: "original.html", in: folder)
            let document = await Self.document(title: "Original HTML", text: html, language: .html, shareURL: url)
            return .source(document)

        case .viewRenderedHTML:
            let html = try await inspector.renderedHTML(for: messageRequest)
            let url = try await Self.write(Data(html.utf8), named: "rendered.html", in: folder)
            let document = await Self.document(title: "Rendered HTML", text: html, language: .html, shareURL: url)
            return .source(document)

        case .viewRawMessage:
            let raw = try await inspector.rawMessage(for: messageRequest)
            let url = try await Self.write(raw.data, named: "original.eml", in: folder)
            let text = await Task.detached(priority: .userInitiated) { Self.displayText(for: raw.data) }.value
            let document = await Self.document(title: "Raw Message", text: text, language: .mime, shareURL: url)
            return .source(document)

        case .exportOriginal:
            let raw = try await inspector.rawMessage(for: messageRequest)
            let url = try await Self.write(raw.data, named: "original.eml", in: folder)
            return .exported(ExportedFile(
                url: url,
                byteCount: raw.data.count,
                summary: "The original message exactly as Gmail delivered it. It opens in Mail and can be added to the test suite as a fixture."
            ))

        case .exportDebugReport:
            let snapshot = try await inspector.snapshot(
                for: messageRequest,
                environment: environment,
                screenshotPNG: screenshot
            )
            let archive = try await Task.detached(priority: .userInitiated) {
                try MessageDebugPackageBuilder.archive(for: snapshot, redacted: redacted)
            }.value
            let name = MessageDebugPackageBuilder.archiveFilename(for: snapshot, redacted: redacted)
            let url = try await Self.write(archive, named: name, in: folder)
            let summary = redacted
                ? "A redacted report: text, addresses, URLs and header values are masked; original.eml and the screenshot are left out."
                : "The full report, with the original message and a screenshot. It holds the email's complete content."
            return .exported(ExportedFile(url: url, byteCount: archive.count, summary: summary))
        }
    }

    private func exportFolder() throws -> URL {
        if let folder { return folder }
        guard !isClosed else { throw CancellationError() }
        let made = try MessageDebugExportDirectory.makeFolder()
        folder = made
        return made
    }

    private nonisolated static func write(_ data: Data, named name: String, in folder: URL) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try MessageDebugExportDirectory.write(data, named: name, in: folder)
        }.value
    }

    /// The source as the viewer shows it. Counting and cutting a source of tens of megabytes
    /// walks it whole, so both run off the main actor.
    private static func document(title: String, text: String, language: SourceLanguage, shareURL: URL) async -> SourceDocument {
        let limit = SourceCodeViewer.maximumDisplayedCharacters
        let (shown, total) = await Task.detached(priority: .userInitiated) { () -> (String, Int?) in
            // UTF-8 bytes bound the characters from above: at or under the limit nothing is cut.
            guard text.utf8.count > limit else { return (text, nil) }
            let count = text.count
            guard count > limit else { return (text, nil) }
            return (String(text.prefix(limit)), count)
        }.value
        guard let total else {
            return SourceDocument(title: title, text: text, fullText: text, language: language, shareURL: shareURL, note: nil)
        }
        return SourceDocument(
            title: title,
            text: shown,
            fullText: text,
            language: language,
            shareURL: shareURL,
            note: "Showing the first \(limit.formatted()) characters of \(total.formatted()). Copy All and Share take the whole source."
        )
    }

    /// The raw message as text for display only: UTF-8 where it is, else ISO-8859-1, which maps
    /// every byte to one character so nothing is hidden. The shared file keeps the bytes.
    nonisolated static func displayText(for data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    private static func workingMessage(for action: MessageDeveloperToolsAction) -> String {
        switch action {
        case .viewOriginalHTML, .viewRawMessage, .exportOriginal: return "Retrieving the original from Gmail…"
        case .viewRenderedHTML: return "Preparing the rendered document…"
        case .exportDebugReport: return "Building the debug report…"
        }
    }
}
#endif
