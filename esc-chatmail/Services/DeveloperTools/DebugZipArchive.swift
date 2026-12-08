import Foundation

/// A minimal ZIP writer (PKWARE APPNOTE 6.3.x) for the debug package: entries are stored, not
/// compressed, so the archive is plain bytes plus headers, needs no dependency, and every entry
/// (`original.eml` above all) comes out of any unzip tool byte for byte. Names are UTF-8
/// (general-purpose flag bit 11). No ZIP64: an archive or entry of 4 GiB or more is refused,
/// which a debug package of one message never reaches.
enum DebugZipArchive {
    struct Entry: Equatable, Sendable {
        let name: String
        let data: Data
    }

    enum ArchiveError: LocalizedError, Equatable {
        case tooLarge
        case invalidName(String)

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "The debug package is too large to archive."
            case .invalidName: return "A debug package entry has an invalid name."
            }
        }
    }

    static func make(_ entries: [Entry], modifiedAt date: Date = Date()) throws -> Data {
        let (dosTime, dosDate) = dosDateTime(date)
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            guard !entry.name.isEmpty, !entry.name.hasPrefix("/"), !entry.name.contains("..") else {
                throw ArchiveError.invalidName(entry.name)
            }
            let nameBytes = Data(entry.name.utf8)
            guard entry.data.count < Int(UInt32.max), archive.count < Int(UInt32.max),
                  nameBytes.count < Int(UInt16.max) else {
                throw ArchiveError.tooLarge
            }
            let crc = CRC32.checksum(entry.data)
            let size = UInt32(entry.data.count)
            let localHeaderOffset = UInt32(archive.count)

            // Local file header.
            archive.appendLittleEndian(UInt32(0x0403_4B50))
            archive.appendLittleEndian(UInt16(20))         // version needed
            archive.appendLittleEndian(UInt16(0x0800))     // flags: UTF-8 names
            archive.appendLittleEndian(UInt16(0))          // method: stored
            archive.appendLittleEndian(dosTime)
            archive.appendLittleEndian(dosDate)
            archive.appendLittleEndian(crc)
            archive.appendLittleEndian(size)               // compressed
            archive.appendLittleEndian(size)               // uncompressed
            archive.appendLittleEndian(UInt16(nameBytes.count))
            archive.appendLittleEndian(UInt16(0))          // extra length
            archive.append(nameBytes)
            archive.append(entry.data)

            // Central directory header.
            centralDirectory.appendLittleEndian(UInt32(0x0201_4B50))
            centralDirectory.appendLittleEndian(UInt16(0x0314))  // made by: UNIX, 2.0
            centralDirectory.appendLittleEndian(UInt16(20))
            centralDirectory.appendLittleEndian(UInt16(0x0800))
            centralDirectory.appendLittleEndian(UInt16(0))
            centralDirectory.appendLittleEndian(dosTime)
            centralDirectory.appendLittleEndian(dosDate)
            centralDirectory.appendLittleEndian(crc)
            centralDirectory.appendLittleEndian(size)
            centralDirectory.appendLittleEndian(size)
            centralDirectory.appendLittleEndian(UInt16(nameBytes.count))
            centralDirectory.appendLittleEndian(UInt16(0))       // extra
            centralDirectory.appendLittleEndian(UInt16(0))       // comment
            centralDirectory.appendLittleEndian(UInt16(0))       // disk number
            centralDirectory.appendLittleEndian(UInt16(0))       // internal attributes
            centralDirectory.appendLittleEndian(UInt32(0o100644) << 16) // external: -rw-r--r--
            centralDirectory.appendLittleEndian(localHeaderOffset)
            centralDirectory.append(nameBytes)
        }

        guard entries.count < Int(UInt16.max),
              archive.count + centralDirectory.count < Int(UInt32.max) else {
            throw ArchiveError.tooLarge
        }
        let centralDirectoryOffset = UInt32(archive.count)
        archive.append(centralDirectory)

        // End of central directory record.
        archive.appendLittleEndian(UInt32(0x0605_4B50))
        archive.appendLittleEndian(UInt16(0))
        archive.appendLittleEndian(UInt16(0))
        archive.appendLittleEndian(UInt16(entries.count))
        archive.appendLittleEndian(UInt16(entries.count))
        archive.appendLittleEndian(UInt32(centralDirectory.count))
        archive.appendLittleEndian(centralDirectoryOffset)
        archive.appendLittleEndian(UInt16(0))
        return archive
    }

    /// Reads back the entries of an archive this type wrote (stored entries only), checking each
    /// CRC. For tests, and for a developer checking a package on the device.
    static func read(_ archive: Data) -> [Entry]? {
        let bytes = [UInt8](archive)
        guard bytes.count >= 22 else { return nil }
        // Find the end-of-central-directory record (no archive comment is written).
        let eocd = bytes.count - 22
        guard readUInt32(bytes, eocd) == 0x0605_4B50 else { return nil }
        let count = Int(readUInt16(bytes, eocd + 10))
        var offset = Int(readUInt32(bytes, eocd + 16))
        var entries: [Entry] = []
        for _ in 0..<count {
            guard offset + 46 <= bytes.count, readUInt32(bytes, offset) == 0x0201_4B50 else { return nil }
            let method = readUInt16(bytes, offset + 10)
            let crc = readUInt32(bytes, offset + 16)
            let size = Int(readUInt32(bytes, offset + 20))
            let nameLength = Int(readUInt16(bytes, offset + 28))
            let extraLength = Int(readUInt16(bytes, offset + 30))
            let commentLength = Int(readUInt16(bytes, offset + 32))
            let localOffset = Int(readUInt32(bytes, offset + 42))
            guard method == 0, offset + 46 + nameLength <= bytes.count else { return nil }
            let name = String(decoding: bytes[(offset + 46)..<(offset + 46 + nameLength)], as: UTF8.self)
            guard localOffset + 30 <= bytes.count, readUInt32(bytes, localOffset) == 0x0403_4B50 else { return nil }
            let localNameLength = Int(readUInt16(bytes, localOffset + 26))
            let localExtraLength = Int(readUInt16(bytes, localOffset + 28))
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart + size <= bytes.count else { return nil }
            let data = Data(bytes[dataStart..<(dataStart + size)])
            guard CRC32.checksum(data) == crc else { return nil }
            entries.append(Entry(name: name, data: data))
            offset += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    private static func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    /// MS-DOS time and date in the device's time zone, clamped to DOS's 1980 epoch.
    static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, parts.year ?? 1980))
        let time = UInt16((parts.hour ?? 0) << 11 | (parts.minute ?? 0) << 5 | (parts.second ?? 0) / 2)
        let day = UInt16((year - 1980) << 9 | (parts.month ?? 1) << 5 | (parts.day ?? 1))
        return (time, day)
    }
}

/// CRC-32 (IEEE 802.3, reflected, polynomial 0xEDB88320), as ZIP uses it.
enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1)
        }
        return value
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { buffer in
            for byte in buffer {
                crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8(value >> 24))
    }
}
