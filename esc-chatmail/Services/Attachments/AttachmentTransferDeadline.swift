import Foundation

/// How long one received attachment's transfer may take, scaled to its size
/// (architecture review 2026-11, attachments-storage-disk#2): a minute, plus the time its
/// response (base64 in JSON, about 1.4 times its size) takes at its share of a 16 KB/s link,
/// and never more than the transfer session's own cap (`NetworkConfig.attachmentTransferResourceTimeout`,
/// 20 minutes), which a size that was not reported gets. One fixed 20 minutes let a small
/// attachment trickling on a stalled link hold one of the two slots (`AttachmentDownloadSlots`)
/// for that long.
///
/// The share is the link divided by the transfers the slots let run at once, because two
/// transfers busy on one link each get half of it: at the link's whole 16 KB/s, two 5 MB
/// attachments on a 200 kbit/s link each needed about 575 s against a 508 s deadline, and both
/// failed at every showing, where the fixed 20 minutes had let them finish. At 8 KB/s a slot,
/// an attachment of about 6.7 MB or more gets the whole 20 minutes, as before. The deadline is
/// a fixed allowance, not one extended while bytes arrive: the session's 60 s idle timer is
/// what ends a stalled transfer. Gmail offers no way to resume an attachment, so a transfer
/// past its deadline starts again from nothing when it is next asked for.
enum AttachmentTransferDeadline {
    /// The slowest link a transfer is given time for, shared by the transfers running at once.
    static let linkBytesPerSecond: Double = 16_384

    static func seconds(
        forByteSize byteSize: Int64,
        sharedBy transfers: Int = AttachmentDownloadSlots.defaultCapacity
    ) -> TimeInterval {
        let cap = NetworkConfig.attachmentTransferResourceTimeout
        guard byteSize > 0 else { return cap }
        let share = linkBytesPerSecond / Double(max(1, transfers))
        return min(cap, 60 + 1.4 * Double(byteSize) / share)
    }

    /// Runs `download` for at most `seconds`, then cancels it and throws `APIError.timeout`, as
    /// a transfer that timed out does. It is a child task, so a cancellation of the caller (a
    /// sign-out's drain) reaches it at once. A file the download hands back that this does not
    /// return, after the deadline or after the caller's cancellation (the decode at the end of
    /// a transfer checks for none), is removed: nobody else will take it.
    static func run(
        seconds: TimeInterval,
        _ download: @escaping @Sendable () async throws -> URL
    ) async throws -> URL {
        let nanoseconds = seconds * 1_000_000_000
        // A deadline that is not finite, or does not fit, is none: `UInt64(.infinity)` traps.
        guard nanoseconds.isFinite, nanoseconds < Double(UInt64.max) else {
            return try await download()
        }
        let sleepNanoseconds = UInt64(max(0, nanoseconds))
        return try await withThrowingTaskGroup(of: URL?.self) { group in
            group.addTask { try await download() }
            group.addTask {
                try await Task.sleep(nanoseconds: sleepNanoseconds)
                return nil
            }
            let first: Result<URL?, Error>
            do {
                first = .success(try await group.next() ?? nil)
            } catch {
                first = .failure(error)
            }
            group.cancelAll()
            while true {
                do {
                    guard let late = try await group.next() else { break }
                    if let late {
                        try? FileManager.default.removeItem(at: late)
                    }
                } catch {
                    continue
                }
            }
            switch first {
            case .success(let file?):
                return file
            case .success(nil):
                throw APIError.timeout
            case .failure(let error):
                throw error
            }
        }
    }
}
