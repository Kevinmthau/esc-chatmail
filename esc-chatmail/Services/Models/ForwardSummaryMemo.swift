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

    init(calendar: Calendar = .current, locale: Locale = .current, now: Date = Date(), hourCycle: Locale.HourCycle? = nil) {
        self.calendar = calendar
        self.locale = locale
        self.hourCycle = hourCycle ?? locale.hourCycle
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
    private let environmentProvider: @Sendable () -> ForwardDateDetectionEnvironment
    private var entries: NSCache<NSManagedObjectID, Entry>?
    private static let maximumEntryCost = 256 * 1024

    init(environmentProvider: @escaping @Sendable () -> ForwardDateDetectionEnvironment = { .init() }) {
        self.environmentProvider = environmentProvider
        let cache = NSCache<NSManagedObjectID, Entry>()
        cache.countLimit = 512
        cache.totalCostLimit = 8 * 1024 * 1024
        entries = cache
    }

    private func retire() {
        lock.withLock { entries = nil }
    }

    /// Stores only the row's forward summary, equal to recomputing the shared parsing rule.
    func value(objectID: NSManagedObjectID?, isForwardedEmail: Bool, isFromMe: Bool,
               chatPreviewText: String?, bodyText: String?, cleanedSnippet: String?, snippet: String?,
               computeOnMiss: Bool, environment: ForwardDateDetectionEnvironment? = nil) -> ForwardedMessageDisplayContent? {
        guard isForwardedEmail else { return nil }
        let environment = environment ?? environmentProvider()
        var hasher = Hasher()
        hasher.combine(isFromMe)
        hasher.combineTranscriptText(chatPreviewText)
        hasher.combineTranscriptText(bodyText)
        hasher.combineTranscriptText(cleanedSnippet)
        hasher.combineTranscriptText(snippet)
        let fingerprint = hasher.finalize()
        lock.lock()
        guard let cache = entries else { lock.unlock(); return nil }
        if let objectID, let entry = cache.object(forKey: objectID),
           entry.fingerprint == fingerprint, entry.environment == environment {
            lock.unlock()
            return entry.content
        }
        lock.unlock()
        guard computeOnMiss else { return nil }
#if DEBUG
        NotificationCenter.default.post(name: ForwardedRowSummary.didParse, object: objectID)
#endif
        let content = ForwardedRowSummary.parse(isFromMe: isFromMe, chatPreviewText: chatPreviewText,
            bodyText: bodyText, cleanedSnippet: cleanedSnippet, snippet: snippet, environment: environment)
        let cost = content?.retainedStringBytes ?? 0
        return lock.withLock {
            guard let cache = entries else { return nil }
            if let objectID {
                if cost <= Self.maximumEntryCost {
                    cache.setObject(Entry(fingerprint: fingerprint, environment: environment, content: content),
                                    forKey: objectID, cost: cost)
                } else {
                    cache.removeObject(forKey: objectID)
                }
            }
            return content
        }
    }

#if DEBUG
    func containsCachedEntry(for objectID: NSManagedObjectID) -> Bool {
        lock.withLock { entries?.object(forKey: objectID) != nil }
    }
#endif
    private final class Entry {
        let fingerprint: Int
        let environment: ForwardDateDetectionEnvironment
        let content: ForwardedMessageDisplayContent?
        init(fingerprint: Int, environment: ForwardDateDetectionEnvironment, content: ForwardedMessageDisplayContent?) {
            self.fingerprint = fingerprint
            self.environment = environment
            self.content = content
        }
    }
}
