import CoreData
import Foundation
import os

/// The detector interprets an undated weekday, "tomorrow" or a time without a
/// date against the local day. Calendar carries its time zone and week rules.
struct ForwardDateDetectionEnvironment: Equatable {
    let calendar: Calendar
    let locale: Locale
    let hourCycle: Locale.HourCycle
    let localDay: Date

    init(calendar: Calendar = .current, locale: Locale = .current, now: Date = Date()) {
        self.calendar = calendar
        self.locale = locale
        self.hourCycle = locale.hourCycle
        self.localDay = calendar.startOfDay(for: now)
    }
}

/// A transcript keeps the memo it opened with. Closing that account drops its entries
/// and permanently disables writes to this instance, even from a parse already in flight.
/// Row mapping and Core Data's queue both read synchronously. The static lock guards
/// the current instance. Its own lock guards the optional cache, and parsing takes neither.
final class ForwardSummaryMemo: @unchecked Sendable {
    private static let active = OSAllocatedUnfairLock(initialState: ForwardSummaryMemo())

    static var current: ForwardSummaryMemo { active.withLock { $0 } }

    static func closeAccountWorkAndClear() {
        active.withLock { $0.retire() }
    }

    static func reopenAccountWork() {
        active.withLock { previous in
            // Restore can reopen directly at launch, without a preceding close.
            previous.retire()
            previous = ForwardSummaryMemo()
        }
    }

    private let lock = NSLock()
    private var entries: NSCache<NSManagedObjectID, Entry>?
    private static let maximumEntryCost = 256 * 1024

    private init() {
        let cache = NSCache<NSManagedObjectID, Entry>()
        cache.countLimit = 512
        cache.totalCostLimit = 8 * 1024 * 1024
        entries = cache
    }

    private func retire() {
        lock.withLock { entries = nil }
    }

    func parsedFields(
        for objectID: NSManagedObjectID,
        text: String?,
        environment: ForwardDateDetectionEnvironment
    ) -> ForwardedMessageDisplayParser.ParsedForward? {
        var hasher = Hasher()
        hasher.combineTranscriptText(text)
        let fingerprint = hasher.finalize()
        if let cached = lock.withLock({ entries?.object(forKey: objectID) }),
           cached.fingerprint == fingerprint, cached.environment == environment {
            return cached.fields
        }

        let fields = ForwardedMessageDisplayParser.parseFields(from: text)
        #if DEBUG
        NotificationCenter.default.post(name: Message.didParseOutgoingForward, object: objectID)
        #endif
        let cost = fields?.retainedStringBytes ?? 0
        lock.withLock {
            if cost <= Self.maximumEntryCost {
                entries?.setObject(
                    Entry(fingerprint: fingerprint, environment: environment, fields: fields),
                    forKey: objectID, cost: cost
                )
            } else {
                entries?.removeObject(forKey: objectID)
            }
        }
        return fields
    }

    private final class Entry {
        let fingerprint: Int
        let environment: ForwardDateDetectionEnvironment
        let fields: ForwardedMessageDisplayParser.ParsedForward?

        init(
            fingerprint: Int,
            environment: ForwardDateDetectionEnvironment,
            fields: ForwardedMessageDisplayParser.ParsedForward?
        ) {
            self.fingerprint = fingerprint
            self.environment = environment
            self.fields = fields
        }
    }
}
