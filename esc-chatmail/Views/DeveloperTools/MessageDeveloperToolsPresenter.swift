import CoreData
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Presents the Developer Tools sheet for a request the context menu made
/// (`MessageDeveloperToolsMenu`). On the Mac, where the menu offers no tools, it does nothing.
///
/// For a debug report the chat is captured first, a moment after the context menu has closed,
/// so `screenshot.png` shows the message as the chat draws it, not the menu over it.
struct MessageDeveloperToolsPresenter: ViewModifier {
    @Binding var request: MessageDeveloperToolsRequest?
    /// True while the sheet covers the chat, from the request until the sheet is gone, so the
    /// chat holds arrivals as under its own sheets (`ChatMessagesView.isChatActiveAndUncovered`).
    @Binding var isPresented: Bool
    let context: NSManagedObjectContext

    #if os(iOS)
    @State private var presented: MessageDeveloperToolsRequest?

    /// Long enough for the context menu's dismissal animation to finish.
    static let screenshotDelayNanoseconds: UInt64 = 600_000_000
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .onChange(of: request?.id) { _, newID in
                guard newID != nil, let pending = request else { return }
                request = nil
                isPresented = true
                Task { @MainActor in
                    var item = pending
                    if item.action == .exportDebugReport {
                        try? await Task.sleep(nanoseconds: Self.screenshotDelayNanoseconds)
                        item.screenshotPNG = Self.captureForegroundWindowPNG()
                    }
                    presented = item
                }
            }
            .sheet(item: $presented) { item in
                MessageDeveloperToolsSheet(request: item, context: context)
            }
            .onChange(of: presented?.id) { _, newID in
                isPresented = newID != nil
            }
        #else
        content
        #endif
    }

    #if os(iOS)
    /// The key window of the foreground scene as PNG, or nil where there is none.
    @MainActor
    static func captureForegroundWindowPNG() -> Data? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              window.bounds.width > 0, window.bounds.height > 0 else {
            return nil
        }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return image.pngData()
    }
    #endif
}
