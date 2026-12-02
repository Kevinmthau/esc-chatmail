import SwiftUI

/// Summary card for an apartment building's BuildingLink notification
/// (`BuildingNotificationPreviewModel`): the building and unit with the event's status over a
/// package (or building) tile, the carrier, the desk's comment ("Placed by the service door"),
/// when and by whom it was logged, and the tracking number. Laid out like
/// `NetlifyDeployPreviewCard`, a header over an icon tile and its lines, and sized to its content:
/// a building sends one of these for every package, and the point of the card is a transcript
/// of them that reads at a glance.
struct BuildingNotificationPreviewCard: View {
    let model: BuildingNotificationPreviewModel
    @Environment(\.emailPreviewCardMetrics) private var metrics

    private var accentColor: Color {
        model.isDelivery ? .brown : .indigo
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            HStack(alignment: .top, spacing: 12) {
                iconTile

                VStack(alignment: .leading, spacing: 5) {
                    Text(model.title)
                        .font(metrics.font(\.titleSize, .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    if let comment = model.comment {
                        Text(comment)
                            .font(metrics.font(\.detailSize, .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let locationLine = model.locationLine {
                        detailRow(systemName: "mappin.and.ellipse", text: locationLine)
                    }

                    if let timeLine = Self.timeAndStaffLine(for: model) {
                        detailRow(systemName: "clock", text: timeLine)
                    }

                    if let trackingNumber = model.trackingNumber {
                        detailRow(systemName: "number", text: trackingNumber)
                            .monospacedDigit()
                    }
                }

                Spacer(minLength: 0)
            }
        }
        .padding(metrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .emailPreviewCardChrome()
    }

    /// "Dec 2, 2:35 PM · Henry Abrego", or whichever half the mail gave.
    static func timeAndStaffLine(for model: BuildingNotificationPreviewModel) -> String? {
        let parts = [model.eventTimeLine, model.staffName].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func accessibilityLabel(for model: BuildingNotificationPreviewModel) -> String {
        [
            model.isDelivery ? "Package" : "Building notice",
            model.status?.displayText,
            model.title,
            model.comment,
            model.locationLine,
            model.eventTimeLine,
            model.staffName.map { "by \($0)" },
            model.trackingNumber.map { "tracking number \($0)" },
            [model.sourceLabel, model.unitLabel].compactMap { $0 }.joined(separator: ", ")
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }

    // MARK: - Subviews

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(model.sourceLabel)
                .font(metrics.font(\.labelSize, .semibold))
                .foregroundStyle(accentColor)
                .lineLimit(1)

            if let unitLabel = model.unitLabel {
                Text(unitLabel)
                    .font(metrics.font(\.labelSize, .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            if let status = model.status {
                Text(status.displayText)
                    .font(metrics.font(\.labelSize, .semibold))
                    .foregroundStyle(statusColor(status))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(statusColor(status).opacity(0.14))
                    )
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var iconTile: some View {
        ZStack {
            RoundedRectangle(cornerRadius: metrics.iconTileSize / 4, style: .continuous)
                .fill(accentColor.opacity(0.15))

            Image(systemName: model.isDelivery ? "shippingbox.fill" : "building.2.fill")
                .font(metrics.font(\.titleSize, .semibold))
                .foregroundStyle(accentColor)
        }
        .frame(width: metrics.iconTileSize, height: metrics.iconTileSize)
        .accessibilityHidden(true)
    }

    private func detailRow(systemName: String, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemName)
                .font(metrics.font(\.secondaryDetailSize, .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 14, alignment: .center)

            // Wraps rather than truncating "Dec 2 at 2:35 PM · Henry Abrego": without the
            // vertical fixed size the stack gave the line one line's height and cut the name.
            Text(text)
                .font(metrics.font(\.secondaryDetailSize))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func statusColor(_ status: BuildingNotificationStatus) -> Color {
        switch status {
        case .delivered: return .green
        case .arrived: return .orange
        case .opened: return .blue
        case .closed: return .secondary
        }
    }
}
