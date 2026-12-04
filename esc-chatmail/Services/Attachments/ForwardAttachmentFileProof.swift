import CryptoKit
import Foundation

/// A digest is reused only while the path still names the same unmodified
/// file. The downloader runs the bounded reads off the main actor.
struct ForwardAttachmentFileProof: Sendable {
    private struct Stamp: Equatable, Sendable {
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init?(_ url: URL) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let inode = attrs[.systemFileNumber] as? NSNumber,
                  let size = attrs[.size] as? NSNumber,
                  let modified = attrs[.modificationDate] as? Date else { return nil }
            self.inode = inode.uint64Value
            self.size = size.uint64Value
            self.modified = modified
        }
    }

    private let stamp: Stamp
    private let digest: SHA256.Digest

    func digest(whileUnchangedAt url: URL, expectedSize: Int64? = nil) -> SHA256.Digest? {
        if let expectedSize, expectedSize != Int64(exactly: stamp.size) { return nil }
        return Stamp(url) == stamp ? digest : nil
    }

    static func read(
        _ urls: Set<URL>, reusing previous: [URL: Self], isActive: @escaping @Sendable () -> Bool
    ) async -> [URL: Self] {
        guard !urls.isEmpty else { return [:] }
        let work = Task.detached(priority: .utility) {
            var result: [URL: Self] = [:]
            for url in urls {
                guard isActive(), !Task.isCancelled else { break }
                if let existing = previous[url], existing.digest(whileUnchangedAt: url) != nil {
                    result[url] = existing
                } else {
                    result[url] = try? readFile(url, isActive: isActive)
                }
            }
            return result
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private static func readFile(_ url: URL, isActive: () -> Bool) throws -> Self? {
        guard let stamp = Stamp(url) else { return nil }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while isActive(), !Task.isCancelled {
            guard let data = try file.read(upToCount: 256 * 1024), !data.isEmpty else {
                guard Stamp(url) == stamp else { return nil }
                return Self(stamp: stamp, digest: hash.finalize())
            }
            hash.update(data: data)
        }
        return nil
    }
}
