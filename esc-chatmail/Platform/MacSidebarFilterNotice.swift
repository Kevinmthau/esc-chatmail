#if os(macOS)
import SwiftUI

/// The Mac sidebar's line above its conversations while a filter is on: which filter, and a
/// button that shows every conversation again. `MacSidebarFilterNoticePolicy` decides whether it
/// shows and its words, and says why it is a line and not a badge on the filter button.
///
/// It is a row of the list, as the banners are, so it scrolls with the conversations; the
/// filter button's icon still names the filter once it has scrolled away. Show All does what
/// choosing All from the filter menu does.
///
/// Words and a button, no icon: the filter button right above it already shows the filter's
/// icon, and without one the longest filter's words fit on one line at the sidebar's narrowest,
/// 260 points (drawn off screen, 2026-12-03; with the icon, "Showing only: Contacts" wrapped).
struct MacSidebarFilterNotice: View {
    let text: String
    let onShowAll: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // Wraps, never truncates: the filter's name is at the end, and a truncated line
            // ("Showing only:…") says nothing about which filter is on.
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Show All", action: onShowAll)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
        }
        // No side padding: the list's own margin puts the words in line with the rows' avatars
        // and the button with their times.
        .padding(.vertical, 8)
    }
}
#endif
