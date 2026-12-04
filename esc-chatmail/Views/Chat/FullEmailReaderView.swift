import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct FullEmailReaderView: View {
    @ObservedObject var session: FullEmailOpenSession
    /// The already-rendered chat preview snapshot, shown instantly until the live WebView confirms paint.
    @State private var snapshotPlaceholder: PlatformImage?
    /// Set once the live WebView reports paint-confirmed readiness, cross-fading the snapshot away.
    @StateObject private var coverTransition = FullEmailReaderCoverTransition()
    @State private var loadedContentSignature: String?

    init(session: FullEmailOpenSession) {
        self.session = session
    }

    var body: some View {
        GeometryReader { geometry in
            // The reader renders nothing off screen at its width (architecture review 2026-11,
            // `web-content-rendering#2`, step 4): a second copy beside the live one cost every open
            // two renders and two loads of each remote resource. A reopen is still adopted,
            // because the reader hands the view it rendered to the pool as it closes
            // (`FullEmailWebViewAdopting.adoptClosedReaderWebView`), and an open with nothing
            // prepared has its HTML prepared by `FullEmailReaderCoordinator.openSession`.
            content(readerWidth: geometry.size.width)
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .presentationDragIndicator(.visible)
        .onReceive(NotificationCenter.default.publisher(for: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification)) { notification in
            session.reloadIfRemoteImageFallbackWarmed(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: HTMLContentLoader.contentSourceDidChangeNotification)) { notification in
            session.reloadIfContentSourceChanged(notification)
        }
        .task(id: session.loadKey) {
            await session.loadReaderContent()
        }
        .task(id: session.messageId) {
            await loadSnapshotPlaceholder()
        }
    }

    @ViewBuilder
    private func content(readerWidth: CGFloat) -> some View {
        switch session.readerState {
        // One case for both: every prepared open moves to `.loadedArtifact` when its load
        // resolves (`FullEmailOpenSession.applyLoadedSource`), and as two cases of the switch the
        // move rebuilt the reader's web view. SwiftUI makes the new view before it dismantles the
        // old one (measured in a hosted probe, iOS 27.0 simulator, 2026-11-28), so the new view's
        // checkout missed the entry the old one still held and the adopted email rendered live a
        // second time, loading its remote resources again.
        case .preparedArtifact(let artifact, placeholder: _), .loadedArtifact(let artifact, placeholder: _):
            loadedContent(artifact: artifact, readerWidth: readerWidth)
        case .loading(let placeholder):
            loadingContent(placeholder: placeholder, isRecovering: false)
        case .recovering(let placeholder):
            loadingContent(placeholder: placeholder, isRecovering: true)
        case .retryableFailure(let placeholder, reason: _):
            failureContent(placeholder: placeholder, allowsRetry: true)
        case .unrecoverableFailure(let placeholder, reason: _):
            failureContent(placeholder: placeholder, allowsRetry: false)
        case .invalidated:
            Color.clear
        }
    }

    @ViewBuilder
    private func loadedContent(artifact: EmailReaderArtifact, readerWidth: CGFloat) -> some View {
        switch artifact.body {
        case .html:
            loadedHTMLContent(artifact: artifact, readerWidth: readerWidth)
        case .plainText(let text):
            OriginalEmailReadableView(text: text)
        }
    }

    /// Loading/recovering: if the rendered chat preview snapshot is already available, show it
    /// immediately so the email appears instantly instead of a bare spinner. With cache warming the
    /// load usually resolves within a frame or two; this mainly covers cold/slow opens.
    @ViewBuilder
    private func loadingContent(placeholder: FullEmailPlaceholder, isRecovering: Bool) -> some View {
        if let snapshotPlaceholder {
            snapshotPlaceholderView(snapshotPlaceholder)
                .overlay(alignment: .bottom) {
                    loadingBanner(text: FullEmailPlaceholderOverlayState.resolving(isRecovering: isRecovering).text)
                }
        } else {
            FullEmailPlaceholderSurface(
                placeholder: placeholder,
                overlayState: .resolving(isRecovering: isRecovering)
            )
        }
    }

    /// Loaded HTML: render the interactive WebView, covering its paint gap with the snapshot
    /// placeholder and cross-fading the placeholder out once the WebView reports paint-confirmed readiness.
    @ViewBuilder
    private func loadedHTMLContent(artifact: EmailReaderArtifact, readerWidth: CGFloat) -> some View {
        if let message = session.message {
            let html = artifact.body.content
            let contentSignature = artifact.renderSignature
            let coverIsVisible = FullEmailReaderCoverPolicy.isVisible(
                hasSnapshot: snapshotPlaceholder != nil, webViewPainted: coverTransition.webViewPainted
            )
            ZStack {
                HTMLMessageView(
                    message: message,
                    html: html,
                    sourceSignature: artifact.sourceSignature,
                    readerWidth: readerWidth,
                    webViewAdoptionProvider: session.webViewAdoptionProvider,
                    suppressesLinkActivation: FullEmailReaderCoverPolicy.suppressesLinkActivation(
                        hasSnapshot: snapshotPlaceholder != nil, webViewPainted: coverTransition.webViewPainted,
                        isFading: coverTransition.isFading
                    ),
                    onLoadFinished: handleWebViewPainted,
                    imageRepairCandidates: artifact.imageRepairContext?.candidateURLs ?? [],
                    repairBrokenImages: { sources in
                        await session.repairBrokenReaderImages(sources, renderSignature: contentSignature)
                    },
                    onLoadFailed: handleWebViewLoadFailed,
                    onAdoptedPrerendered: handleAdoptedPrerendered
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if coverIsVisible, let snapshotPlaceholder {
                    snapshotPlaceholderView(snapshotPlaceholder)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .onAppear {
                handleLoadedContentSignature(contentSignature)
            }
            .onChange(of: contentSignature) { _, newSignature in
                handleLoadedContentSignature(newSignature)
            }
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func failureContent(placeholder: FullEmailPlaceholder, allowsRetry: Bool) -> some View {
        if let snapshotPlaceholder {
            // Never dead-end on a blank "Unavailable" card when the rendered preview is still on hand.
            snapshotPlaceholderView(snapshotPlaceholder)
                .overlay(alignment: .bottom) {
                    if allowsRetry {
                        Button {
                            session.retry()
                        } label: {
                            SwiftUI.Label("Reload full email", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, 20)
                    }
                }
        } else {
            FullEmailPlaceholderSurface(
                placeholder: placeholder,
                overlayState: .failure(allowsRetry: allowsRetry),
                retryAction: allowsRetry ? { session.retry() } : nil
            )
        }
    }

    private func snapshotPlaceholderView(_ image: PlatformImage) -> some View {
        GeometryReader { geometry in
            Image(platformImage: image)
                .resizable()
                .interpolation(.medium)
                .scaledToFit()
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.systemBackground)
    }

    private func loadingBanner(text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 20)
    }

    private func handleWebViewPainted() {
        coverTransition.reveal()
    }

    private func handleWebViewLoadFailed() {
        coverTransition.reset()
    }

    /// A pre-rendered WebView was adopted, so the email is already painted and no masking is needed.
    private func handleAdoptedPrerendered() {
        coverTransition.showImmediately()
    }

    private func loadSnapshotPlaceholder() async {
        guard snapshotPlaceholder == nil, let message = session.message else {
            return
        }
        let candidates = await RenderedMessageCache.shared.snapshotMetadataNewestFirst(messageId: message.id)
        guard let entry = await FullEmailReaderSnapshotPlaceholderLookup.newestLoadable(candidates, load: { key in
                  await EmailPreviewSnapshotCache.shared.load(for: key)
              }),
              let image = PlatformImage(data: entry.imageData),
              !Task.isCancelled else {
            return
        }
        snapshotPlaceholder = image
        if !session.readerState.hasLoadedContent {
            session.reloadPreservingContent()
        }
    }

    private func handleLoadedContentSignature(_ signature: String) {
        guard loadedContentSignature != signature else {
            return
        }

        loadedContentSignature = signature
        coverTransition.reset()
    }
}

enum FullEmailPlaceholderOverlayState: Equatable {
    case loading(String)
    case message(String)

    static func resolving(isRecovering: Bool) -> FullEmailPlaceholderOverlayState {
        .loading(isRecovering ? "Recovering original email…" : "Loading full email…")
    }

    static func failure(allowsRetry: Bool) -> FullEmailPlaceholderOverlayState? {
        allowsRetry ? nil : .message("Original email unavailable")
    }

    var text: String {
        switch self {
        case .loading(let text), .message(let text):
            return text
        }
    }

    var showsProgress: Bool {
        switch self {
        case .loading:
            return true
        case .message:
            return false
        }
    }
}

private struct FullEmailPlaceholderSurface: View {
    let placeholder: FullEmailPlaceholder
    let overlayState: FullEmailPlaceholderOverlayState?
    var retryAction: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let previewText = placeholder.previewText {
                Text(previewText)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.systemBackground)
        .overlay(alignment: .bottom) {
            overlay
        }
    }

    @ViewBuilder
    private var overlay: some View {
        if let retryAction {
            Button {
                retryAction()
            } label: {
                SwiftUI.Label("Reload full email", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .padding(.bottom, 20)
        } else if let overlayState {
            HStack(spacing: 8) {
                if overlayState.showsProgress {
                    ProgressView().controlSize(.small)
                }
                Text(overlayState.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 20)
        }
    }
}

private struct OriginalEmailReadableView: View {
    let text: String

    var body: some View {
        ScrollView {
            Text(Self.linkifiedAttributedString(from: text))
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(18)
        }
        .background(Color.systemBackground)
        .tint(.blue)
        // The detector below links any scheme and host in the text (`smb:`, another app's private
        // scheme, `http://192.168.0.1`), so a click follows the WebView reader's link rules.
        .opensEmailTextLinksWithReaderPolicy()
    }

    private static func linkifiedAttributedString(from text: String) -> AttributedString {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: PlatformFont.preferredFont(forTextStyle: .body),
                .foregroundColor: PlatformColor.label
            ]
        )

        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(location: 0, length: attributed.length)
            for match in detector.matches(in: text, options: [], range: range) {
                guard let url = match.url else {
                    continue
                }
                attributed.addAttribute(.link, value: url, range: match.range)
            }
        }

        return AttributedString(attributed)
    }
}

struct FullEmailReaderCoverPolicy {
    static func isVisible(hasSnapshot: Bool, webViewPainted: Bool) -> Bool {
        hasSnapshot && !webViewPainted
    }

    static func suppressesLinkActivation(hasSnapshot: Bool, webViewPainted: Bool, isFading: Bool) -> Bool {
        hasSnapshot && (!webViewPainted || isFading)
    }
}

/// Keeps navigation blocked until SwiftUI has removed the fading snapshot.
@MainActor
final class FullEmailReaderCoverTransition: ObservableObject {
    @Published private(set) var webViewPainted = false
    @Published private(set) var isFading = false
    private var generation = 0

    func reveal() {
        guard !webViewPainted else { return }
        generation += 1
        let currentGeneration = generation
        isFading = true
        withAnimation(.easeOut(duration: 0.25), completionCriteria: .removed) {
            webViewPainted = true
        } completion: {
            guard self.generation == currentGeneration else { return }
            self.isFading = false
        }
    }

    func reset() {
        generation += 1
        isFading = false
        webViewPainted = false
    }

    func showImmediately() {
        generation += 1
        isFading = false
        webViewPainted = true
    }
}
