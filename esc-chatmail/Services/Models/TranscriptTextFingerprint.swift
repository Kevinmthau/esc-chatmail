import Foundation

extension Hasher {
    /// A process-local fingerprint of the exact scalars, including the boundary
    /// between fields and the difference between nil and empty. Core Data can
    /// hand back an NSString-backed body. Read its UTF-16 units directly so
    /// hashing it on each mapping doesn't first transcode the whole body.
    mutating func combineTranscriptText(_ text: String?) {
        guard let text else {
            combine(-1)
            return
        }

        let string = text as NSString
        let length = string.length
        combine(length)
        guard length > 0 else { return }
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: min(length, 1024)) { buffer in
            var offset = 0
            while offset < length {
                let count = min(buffer.count, length - offset)
                string.getCharacters(buffer.baseAddress!, range: NSRange(location: offset, length: count))
                combine(bytes: UnsafeRawBufferPointer(start: buffer.baseAddress, count: count * MemoryLayout<UInt16>.stride))
                offset += count
            }
        }
    }
}
