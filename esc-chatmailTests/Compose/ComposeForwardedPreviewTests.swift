import XCTest
@testable import esc_chatmail

/// The Forward sheet's preview is built off the main actor and published only for the latest
/// appearance asked for (architecture review 2026-11, content-pipeline-cpu#6).
@MainActor
final class ComposeForwardedPreviewTests: XCTestCase {
    private nonisolated static let forwardedHTML = "<html><body><p>Forwarded HTML body</p></body></html>"

    private func makeViewModel(
        builder: @escaping ForwardedPreviewBuilder,
        forwardedHTMLBody: String? = ComposeForwardedPreviewTests.forwardedHTML
    ) -> ComposeViewModel {
        let tokenManager = MockTokenManager()
        let authSession = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(suiteName: "ComposeForwardedPreviewTests.\(UUID().uuidString)")!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        authSession.userEmail = "me@example.com"
        let dependencies = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager)
        )
        let viewModel = ComposeViewModel(
            mode: .forward(ComposeForwardModeContext(
                id: "forward-\(UUID().uuidString)",
                initialSubject: "Fwd: Original Subject",
                forwardedPlainTextBody: "Forwarded body",
                forwardedHTMLBody: forwardedHTMLBody,
                forwardedInlineAttachmentInfos: [],
                forwardedRegularAttachments: []
            )),
            dependencies: dependencies.makeComposeDependencies(),
            forwardedPreviewBuilder: builder
        )
        viewModel.setupForMode()
        return viewModel
    }

    private static func built(_ isDarkMode: Bool) -> String {
        "\(isDarkMode ? "dark" : "light"):\(forwardedHTML)"
    }

    // Revert-check: `Task.detached` in `updateForwardedPreviewHTML` (a plain `Task` there
    // inherits the main actor, and the build is recorded on the main thread).
    func testUpdateForwardedPreviewHTML_buildsOffTheMainActor_andShowsPreparingUntilBuilt() async throws {
        let gate = GatedForwardedPreviewBuilder(holding: [false])
        let viewModel = makeViewModel(builder: gate.builder)
        XCTAssertEqual(viewModel.forwardedPreview, .preparing)

        let task = try XCTUnwrap(viewModel.updateForwardedPreviewHTML(isDarkMode: false))
        XCTAssertEqual(viewModel.forwardedPreview, .preparing)

        gate.release(isDarkMode: false)
        await task.value

        XCTAssertEqual(viewModel.forwardedPreview, .html(Self.built(false), isDarkMode: false))
        XCTAssertEqual(gate.recordedCalls, [.init(isDarkMode: false, ranOnMainThread: false)])
    }

    // Revert-check: the `forwardedPreviewRequestedDarkMode == isDarkMode` check in
    // `finishForwardedPreviewBuild` (the light build, finishing last, is published).
    func testUpdateForwardedPreviewHTML_lightThenDark_darkFinishingFirst_endsDark() async throws {
        // The light build is held, so the dark one, which is not, finishes first.
        let gate = GatedForwardedPreviewBuilder(holding: [false])
        let viewModel = makeViewModel(builder: gate.builder)

        let light = try XCTUnwrap(viewModel.updateForwardedPreviewHTML(isDarkMode: false))
        let dark = try XCTUnwrap(viewModel.updateForwardedPreviewHTML(isDarkMode: true))

        await dark.value
        XCTAssertEqual(viewModel.forwardedPreview, .html(Self.built(true), isDarkMode: true))

        gate.release(isDarkMode: false)
        await light.value
        XCTAssertEqual(viewModel.forwardedPreview, .html(Self.built(true), isDarkMode: true))
    }

    // Revert-check: the `if case .html = forwardedPreview` branch that keeps the shown
    // preview (a change of appearance then shows the placeholder while it builds).
    func testUpdateForwardedPreviewHTML_atAChangeOfAppearance_keepsTheShownPreviewUntilTheNewOneIsBuilt() async throws {
        let gate = GatedForwardedPreviewBuilder(holding: [true])
        let viewModel = makeViewModel(builder: gate.builder)
        let light = try XCTUnwrap(viewModel.updateForwardedPreviewHTML(isDarkMode: false))
        await light.value

        let dark = try XCTUnwrap(viewModel.updateForwardedPreviewHTML(isDarkMode: true))
        XCTAssertEqual(viewModel.forwardedPreview, .html(Self.built(false), isDarkMode: false))

        gate.release(isDarkMode: true)
        await dark.value
        XCTAssertEqual(viewModel.forwardedPreview, .html(Self.built(true), isDarkMode: true))
    }

    // Revert-check: the `forwardedPreviewBuildsInFlight` guard (asking again starts a second
    // build of the same appearance).
    func testUpdateForwardedPreviewHTML_askedAgainForAnAppearanceBeingBuilt_startsNoSecondBuild() async throws {
        let gate = GatedForwardedPreviewBuilder(holding: [false])
        let viewModel = makeViewModel(builder: gate.builder)

        let light = try XCTUnwrap(viewModel.updateForwardedPreviewHTML(isDarkMode: false))
        XCTAssertNil(viewModel.updateForwardedPreviewHTML(isDarkMode: false))
        let dark = try XCTUnwrap(viewModel.updateForwardedPreviewHTML(isDarkMode: true))
        // Back to light while its first build still runs: that build answers it.
        XCTAssertNil(viewModel.updateForwardedPreviewHTML(isDarkMode: false))

        // The dark build is not held; it finishes, for an appearance no longer asked for.
        await dark.value
        XCTAssertEqual(viewModel.forwardedPreview, .preparing)

        gate.release(isDarkMode: false)
        await light.value
        XCTAssertEqual(viewModel.forwardedPreview, .html(Self.built(false), isDarkMode: false))
        XCTAssertEqual(gate.recordedCalls.map(\.isDarkMode).sorted { !$0 && $1 }, [false, true])
    }

    // Revert-check: `!hasDiscarded` in `finishForwardedPreviewBuild` (a build that finishes
    // after the sheet was discarded is published).
    func testUpdateForwardedPreviewHTML_buildFinishingAfterDiscard_publishesNothing() async throws {
        let gate = GatedForwardedPreviewBuilder(holding: [false])
        let viewModel = makeViewModel(builder: gate.builder)

        let light = try XCTUnwrap(viewModel.updateForwardedPreviewHTML(isDarkMode: false))
        viewModel.discard()
        gate.release(isDarkMode: false)
        await light.value

        XCTAssertEqual(viewModel.forwardedPreview, .preparing)
        XCTAssertNil(viewModel.updateForwardedPreviewHTML(isDarkMode: true))
    }

    // Revert-check: the initial state taken from the mode in `ComposeViewModel.init` (a
    // forward with stored HTML then opens on the 160-point plain-text box).
    func testForwardedPreview_opensOnThePlaceholderOnlyWhereThereIsStoredHTML() {
        let gate = GatedForwardedPreviewBuilder(holding: [])
        XCTAssertEqual(makeViewModel(builder: gate.builder).forwardedPreview, .preparing)

        let withoutHTML = makeViewModel(builder: gate.builder, forwardedHTMLBody: nil)
        XCTAssertEqual(withoutHTML.forwardedPreview, .plainText)
        XCTAssertNil(withoutHTML.updateForwardedPreviewHTML(isDarkMode: false))
        XCTAssertEqual(withoutHTML.forwardedPreview, .plainText)
        XCTAssertTrue(gate.recordedCalls.isEmpty)
    }

    // Revert-check: `previewIsDarkMode` in `ComposeForwardQuoteCard.messageBody` (the
    // environment's `isDarkMode` there), and the `HTMLPreviewPage.isDark` around it, which gives
    // an email that sets its own colors a light web view for its light page
    // (`WebViewRepresentableTests` mounts one). HONEST SCOPE: read from source; no test mounts the
    // sheet, so the web view's single reload is not observed.
    func testComposeView_drawsThePreviewWithItsOwnAppearance_andAPlaceholderAsTallAsIt() throws {
        let path = "esc-chatmail/Views/Compose/ComposeForwardQuoteCard.swift"
        let source = try repositorySource(path)
        let section = try sourceBlock(
            after: "private var messageBody: some View {",
            open: "{",
            close: "}",
            in: source,
            path: path
        )
        let webView = try sourceBlock(after: "BaseEmailWebView(", open: "(", close: ")", in: section, path: path)
        let appearanceArguments = webView.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("isDarkMode:") }
        XCTAssertEqual(
            appearanceArguments,
            ["isDarkMode: HTMLPreviewPage.isDark(previewHTML, inDarkMode: previewIsDarkMode),"],
            webView
        )

        let preparingStart = try XCTUnwrap(section.range(of: "case .preparing:"))
        let preparingEnd = try XCTUnwrap(section.range(of: "case .plainText:"))
        let placeholder = section[preparingStart.upperBound..<preparingEnd.lowerBound]
        XCTAssertTrue(
            placeholder.contains(".frame(height: ComposeForwardQuote.htmlBodyHeight)"),
            String(placeholder)
        )
        XCTAssertTrue(
            try sourceBlock(after: "case .html(", open: "(", close: ")", in: section, path: path)
                .contains("previewIsDarkMode")
        )
        XCTAssertTrue(webView.contains("mode: .scrollingSimplePreview,"), webView)
        XCTAssertTrue(source.contains("plainBodyIsComplete: plainBodyIsComplete"))
    }
}

/// A preview builder that records each call and, for the appearances it holds, waits for the test
/// to release the build; the others return at once. A held build blocks the cooperative-pool
/// thread it runs on, and each test holds one appearance at most, so one thread is enough: two
/// held at once needed a pool two wide, and with one the first build's wait timed out.
/// `@unchecked Sendable`: `lock` guards `calls`; the semaphores are thread-safe and `held` is
/// immutable.
private final class GatedForwardedPreviewBuilder: @unchecked Sendable {
    struct Call: Equatable {
        let isDarkMode: Bool
        let ranOnMainThread: Bool
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    private let lightGate = DispatchSemaphore(value: 0)
    private let darkGate = DispatchSemaphore(value: 0)
    private let held: Set<Bool>

    init(holding held: Set<Bool>) {
        precondition(held.count <= 1, "Hold one appearance at most: a held build blocks a pool thread")
        self.held = held
    }

    var recordedCalls: [Call] {
        lock.withLock { calls }
    }

    func release(isDarkMode: Bool) {
        (isDarkMode ? darkGate : lightGate).signal()
    }

    var builder: ForwardedPreviewBuilder {
        { [self] html, isDarkMode in
            let ranOnMainThread = Thread.isMainThread
            lock.withLock {
                calls.append(Call(isDarkMode: isDarkMode, ranOnMainThread: ranOnMainThread))
            }
            if held.contains(isDarkMode) {
                // Bounded, so a build that ran on the main thread ends the test instead of
                // hanging it.
                _ = (isDarkMode ? darkGate : lightGate).wait(timeout: .now() + 5)
            }
            return "\(isDarkMode ? "dark" : "light"):\(html)"
        }
    }
}
