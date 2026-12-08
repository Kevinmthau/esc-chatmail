#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A native, read-only source viewer: monospaced, highlighted (`SourceSyntaxHighlighter`), with
/// line numbers, search, horizontal scrolling or line wrapping, Copy All and Share.
///
/// It shows the source as text and nothing else: no web view, no `AttributedString(html:)`,
/// nothing that could load a remote resource or run a script. Share warns first, then hands the
/// file on through the system share sheet.
struct SourceCodeViewer: View {
    /// Longer sources are shown cut to this many characters (Share exports them whole), so a
    /// raw message carrying megabytes of base64 attachments stays responsive.
    static let maximumDisplayedCharacters = 2_000_000

    let text: String
    /// The whole source, which Copy All copies; `text` may be cut to `maximumDisplayedCharacters`.
    let fullText: String
    let language: SourceLanguage
    let shareURL: URL?
    let note: String?

    @State private var lines: [SourceLine] = []
    @State private var isPreparing = true
    @State private var wrapsLines = false
    @State private var query = ""
    @State private var matchLineIDs: [Int] = []
    @State private var currentMatchIndex = 0
    @State private var didCopy = false
    @State private var isConfirmingShare = false
    @State private var isConfirmingCopy = false
    @State private var sharedFile: SharedFile?

    private var currentMatchLineID: Int? {
        matchLineIDs.indices.contains(currentMatchIndex) ? matchLineIDs[currentMatchIndex] : nil
    }

    private var numberDigits: Int {
        String(lines.last(where: { $0.number != nil })?.number ?? 1).count
    }

    var body: some View {
        VStack(spacing: 0) {
            if let note {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            }
            if isPreparing {
                ProgressView("Preparing source…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                sourceList
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search source")
        .onSubmit(of: .search) { moveMatch(by: 1) }
        // Keyed on the preparation too: a query typed while the lines were being prepared is
        // searched again once they arrive.
        .task(id: SearchKey(query: query, isPreparing: isPreparing)) { await updateMatches() }
        .task { await prepareLines() }
        .toolbar { bottomBar }
        .alert("Share Source?", isPresented: $isConfirmingShare) {
            Button("Share") {
                if let shareURL { sharedFile = SharedFile(url: shareURL) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(MessageDeveloperToolsCopy.shareSourceWarning)
        }
        .alert("Copy Source?", isPresented: $isConfirmingCopy) {
            Button("Copy") {
                // Kept on this device and for an hour at most.
                UIPasteboard.general.setItems(
                    [[UTType.plainText.identifier: fullText]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(3600)]
                )
                didCopy = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(MessageDeveloperToolsCopy.copySourceWarning)
        }
        .sheet(item: $sharedFile) { shared in
            ActivityShareSheet(items: [shared.url])
                .presentationDetents([.medium, .large])
        }
    }

    private var sourceList: some View {
        ScrollViewReader { proxy in
            ScrollView(wrapsLines ? .vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines) { line in
                        SourceLineRow(
                            line: line,
                            numberDigits: numberDigits,
                            wrapsLines: wrapsLines,
                            query: query,
                            isCurrentMatch: line.id == currentMatchLineID
                        )
                        .id(line.id)
                    }
                }
                .padding(.vertical, 8)
                .textSelection(.enabled)
            }
            .onChange(of: currentMatchLineID) { _, lineID in
                guard let lineID else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(lineID, anchor: .center)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var bottomBar: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            Button { moveMatch(by: -1) } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(matchLineIDs.isEmpty)
            .accessibilityLabel("Previous match")
            Button { moveMatch(by: 1) } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(matchLineIDs.isEmpty)
            .accessibilityLabel("Next match")
            Text(matchSummary)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
            Button { wrapsLines.toggle() } label: {
                Image(systemName: wrapsLines ? "arrow.left.and.right.text.vertical" : "text.alignleft")
            }
            .accessibilityLabel(wrapsLines ? "Turn off line wrapping" : "Wrap lines")
            Button {
                // Warned first, as Share is: the general pasteboard reaches other apps and,
                // through Universal Clipboard, the user's other devices.
                isConfirmingCopy = true
            } label: {
                Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
            }
            .accessibilityLabel("Copy all")
            if shareURL != nil {
                Button { isConfirmingShare = true } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Share")
            }
        }
    }

    private var matchSummary: String {
        guard !query.isEmpty else { return "\(lines.count.formatted()) lines" }
        guard !matchLineIDs.isEmpty else { return "No matches" }
        return "\(currentMatchIndex + 1) of \(matchLineIDs.count)"
    }

    private func moveMatch(by step: Int) {
        guard !matchLineIDs.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex + step + matchLineIDs.count) % matchLineIDs.count
    }

    private func prepareLines() async {
        let text = text
        let language = language
        let prepared = await Task.detached(priority: .userInitiated) {
            SourceSyntaxHighlighter.lines(for: text, language: language)
        }.value
        lines = prepared
        isPreparing = false
    }

    /// Lines holding the query, case-insensitively, a moment after typing stops.
    private func updateMatches() async {
        let query = query
        guard !query.isEmpty else {
            matchLineIDs = []
            currentMatchIndex = 0
            return
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled else { return }
        let lines = lines
        let matches = await Task.detached(priority: .userInitiated) {
            lines.filter { $0.text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.map(\.id)
        }.value
        guard !Task.isCancelled else { return }
        matchLineIDs = matches
        currentMatchIndex = 0
    }
}

/// What a search is run again for: a new query, or the prepared lines arriving.
private struct SearchKey: Equatable {
    let query: String
    let isPreparing: Bool
}

/// One line: its number (blank-padded so the column lines up) and its highlighted text.
private struct SourceLineRow: View, Equatable {
    let line: SourceLine
    let numberDigits: Int
    let wrapsLines: Bool
    let query: String
    let isCurrentMatch: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(numberLabel)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if wrapsLines {
                Text(attributedText)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(attributedText)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 8)
        .background(isCurrentMatch ? Color.yellow.opacity(0.3) : Color.clear)
    }

    private var numberLabel: String {
        let label = line.number.map(String.init) ?? "↪"
        return String(repeating: " ", count: max(0, numberDigits - label.count)) + label
    }

    private var attributedText: AttributedString {
        var result = AttributedString()
        if line.segments.isEmpty { return AttributedString(" ") }
        for segment in line.segments {
            var piece = AttributedString(segment.text)
            piece.foregroundColor = SourceTokenPalette.color(for: segment.kind)
            result.append(piece)
        }
        guard !query.isEmpty else { return result }
        var searchStart = result.startIndex
        while searchStart < result.endIndex,
              let range = result[searchStart...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
            result[range].backgroundColor = Color.yellow.opacity(0.6)
            searchStart = range.upperBound
        }
        return result
    }
}

/// Token colors: system colors, legible in light and dark appearance.
enum SourceTokenPalette {
    static func color(for kind: SourceTokenKind) -> Color {
        switch kind {
        case .text: return .primary
        case .tag: return .blue
        case .attributeName, .headerName: return .purple
        case .attributeValue, .string: return .red
        case .punctuation: return .secondary
        case .comment: return .green
        case .entity, .number: return .orange
        case .boundary: return .teal
        case .keyword: return .pink
        }
    }
}
#endif
