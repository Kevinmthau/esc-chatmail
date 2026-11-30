import SwiftUI

/// The centered time line the transcript draws above a row that starts a new day or follows a
/// long gap: the day in bold and the time, as in Messages ("**Today** 2:14 PM").
///
/// It is part of the row it stands above, not a row of its own, so the transcript's row
/// identities, its realization records and its newest-row check never see it
/// (`ChatTimestampSeparatorPolicy`).
///
/// Its label reads the transcript's `calendarDay` (`CalendarDayClock`), so a time line that stays
/// mounted across midnight says "Yesterday" the next morning (architecture review 2026-11,
/// gap-wall-clock-time#5). Only the label: where a time line stands is decided from the two
/// messages' dates alone (`ChatTranscriptRunPolicy.placement`), so a new day adds or removes no
/// line and no row changes height. The label is one line (`lineLimit(1)`) at either word.
struct ChatTimestampSeparator: View {
    let date: Date

    @Environment(\.calendarDay) private var calendarDay
    @Environment(\.locale) private var locale

    var body: some View {
        let label = ChatTimestampSeparatorPolicy.label(
            for: date,
            now: Date(),
            calendar: calendarDay.calendar,
            locale: locale
        )
        // Interpolated rather than joined with `+`, which macOS 26 deprecates.
        let day = Text(label.day).fontWeight(.semibold)
        let time = Text(label.time)
        Text("\(day) \(time)")
            .font(Self.font)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.top, Self.topPadding)
            .padding(.bottom, Self.bottomPadding)
            .accessibilityAddTraits(.isHeader)
    }

    /// 11 points, Messages' size on the Mac as read from a screenshot.
    static let font = Font.system(size: 11)
    static let topPadding: CGFloat = 12
    static let bottomPadding: CGFloat = 6
}
