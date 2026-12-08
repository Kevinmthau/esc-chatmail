import CoreData
import SwiftUI

/// The Developer Tools actions for one message.
enum MessageDeveloperToolsAction: String, CaseIterable, Identifiable, Sendable {
    case viewOriginalHTML
    case viewRenderedHTML
    case viewRawMessage
    case exportOriginal
    case exportDebugReport

    var id: String { rawValue }

    var title: String {
        switch self {
        case .viewOriginalHTML: return "View Original HTML"
        case .viewRenderedHTML: return "View Rendered HTML"
        case .viewRawMessage: return "View Raw Message"
        case .exportOriginal: return "Export Original (.eml)"
        case .exportDebugReport: return "Export Debug Report"
        }
    }

    var systemImage: String {
        switch self {
        case .viewOriginalHTML: return "chevron.left.forwardslash.chevron.right"
        case .viewRenderedHTML: return "doc.richtext"
        case .viewRawMessage: return "envelope.open"
        case .exportOriginal: return "square.and.arrow.up"
        case .exportDebugReport: return "shippingbox"
        }
    }

    /// Whether the action writes a file to share, and so warns first.
    var isExport: Bool {
        self == .exportOriginal || self == .exportDebugReport
    }
}

/// One Developer Tools action asked for one message, by its row's object ID.
struct MessageDeveloperToolsRequest: Identifiable {
    let id = UUID()
    let action: MessageDeveloperToolsAction
    let messageObjectID: NSManagedObjectID
    /// The chat as drawn when the action was asked for (`exportDebugReport` only).
    var screenshotPNG: Data?
}

/// The Developer Tools submenu of a message's context menu. Shown only while Developer Mode is
/// on (`DeveloperModePreferences`) and only where the tools exist (`isAvailable`): iOS. The Mac
/// keeps its menu unchanged; its sheets follow rules (`appSheet`, `MacSheetChrome`) these tools
/// were not built for.
struct MessageDeveloperToolsMenu: View {
    static var isAvailable: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    let onSelect: (MessageDeveloperToolsAction) -> Void

    var body: some View {
        Menu {
            Section {
                ForEach([MessageDeveloperToolsAction.viewOriginalHTML, .viewRenderedHTML, .viewRawMessage]) { action in
                    Button { onSelect(action) } label: {
                        SwiftUI.Label(action.title, systemImage: action.systemImage)
                    }
                }
            }
            Section {
                ForEach([MessageDeveloperToolsAction.exportOriginal, .exportDebugReport]) { action in
                    Button { onSelect(action) } label: {
                        SwiftUI.Label(action.title, systemImage: action.systemImage)
                    }
                }
            }
        } label: {
            SwiftUI.Label("Developer Tools", systemImage: "hammer")
        }
    }
}
