import SwiftUI

/// The card of an email that delivers a sign-in or verification code
/// (`VerificationCodePreviewModel`): who sent it, what the code is and how long it works, over a
/// field holding the code. The field is the Copy button, all of it; the rest of the card opens
/// the original, as on every card.
///
/// Two controls where every other preview card is one, so the card is not wrapped in a Button by
/// `EmailContentSection`: it holds both, side by side and never one inside the other, and says the
/// row's prefix on the first (`docs/contracts/accessibility.md`: each control stays an element of
/// its own).
struct VerificationCodePreviewCard: View {
    private let model: VerificationCodePreviewModel
    private let accessibilityPrefix: String?
    private let onOpen: () -> Void
    private let copyText: @MainActor (String) -> Void
    @Environment(\.emailPreviewCardMetrics) private var metrics
    /// Counts the copies, so a second one starts the "Copied" time over.
    @State private var copyCount = 0
    @State private var showsCopied = false

    private static let copiedDisplayNanoseconds: UInt64 = 2_000_000_000

    /// Declared, not memberwise: under CI's Swift 6.3 the private state's initial values make the
    /// memberwise initializer private.
    init(
        model: VerificationCodePreviewModel,
        accessibilityPrefix: String?,
        onOpen: @escaping () -> Void,
        copyText: @escaping @MainActor (String) -> Void
    ) {
        self.model = model
        self.accessibilityPrefix = accessibilityPrefix
        self.onOpen = onOpen
        self.copyText = copyText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                heading
                    .padding([.horizontal, .top], metrics.cardPadding)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Self.accessibilityLabel(for: model))
            .accessibilityHint("Opens the full original email")
            .modifier(MessageRowAccessibilityLabel(prefix: accessibilityPrefix))

            Button(action: copy) {
                codeField
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showsCopied ? "Copied" : "Copy code")
            // Read out one character at a time: "482913" is no number.
            .accessibilityValue(Text(model.code).speechSpellsOutCharacters())
            .accessibilityInputLabels(["Copy", "Copy code"])
            .padding([.horizontal, .bottom], metrics.cardPadding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .emailPreviewCardChrome()
        .task(id: copyCount) {
            guard copyCount > 0,
                  await Task.sleepUnlessCancelled(nanoseconds: Self.copiedDisplayNanoseconds) else {
                return
            }
            showsCopied = false
        }
    }

    private func copy() {
        copyText(model.copyText)
        showsCopied = true
        copyCount += 1
    }

    static func accessibilityLabel(for model: VerificationCodePreviewModel) -> String {
        [model.title, model.sourceLabel.map { "from \($0)" }, model.lifetime]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    // MARK: - Subviews

    private var heading: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let sourceLabel = model.sourceLabel {
                Text(sourceLabel)
                    .font(metrics.font(\.labelSize, .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(model.title)
                .font(metrics.font(\.titleSize, .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let lifetime = model.lifetime {
                Text(lifetime)
                    .font(metrics.font(\.secondaryDetailSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var codeField: some View {
        HStack(spacing: 8) {
            Text(model.code)
                // Monospaced, which tells a 0 from an O and a 1 from an l.
                .font(.system(size: metrics.amountSize, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                // Scaled to fit its width alone: offered too little height, the text shrank too,
                // and a six-digit code was drawn smaller than an eight-digit one.
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack(spacing: 4) {
                Image(systemName: showsCopied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(showsCopied ? Color.green : Color.blue)
                // The word in green was about 1.7:1 on this field in light mode.
                Text(showsCopied ? "Copied" : "Copy")
                    .foregroundStyle(showsCopied ? Color.primary : Color.blue)
            }
            .font(metrics.font(\.detailSize, .semibold))
            .lineLimit(1)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.blue.opacity(0.12))
        )
        .contentShape(Rectangle())
    }
}
