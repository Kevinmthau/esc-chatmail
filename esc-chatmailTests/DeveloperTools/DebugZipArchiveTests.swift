import XCTest
@testable import esc_chatmail

final class DebugZipArchiveTests: XCTestCase {
    /// The check value every CRC-32 implementation publishes.
    func testCRC32_standardCheckValue() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum(Data()), 0)
    }

    /// Entries come back byte for byte, binary and empty ones included, with UTF-8 names.
    func testMakeThenRead_entries_roundTripByteForByte() throws {
        let binary = Data((0...255).map { UInt8($0) } + [0x0D, 0x0A, 0x00])
        let entries = [
            DebugZipArchive.Entry(name: "original.eml", data: binary),
            DebugZipArchive.Entry(name: "empty.txt", data: Data()),
            DebugZipArchive.Entry(name: "reçu.json", data: Data("{\"a\":1}".utf8))
        ]

        let archive = try DebugZipArchive.make(entries, modifiedAt: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(DebugZipArchive.read(archive), entries)
        XCTAssertEqual(archive.prefix(4), Data([0x50, 0x4B, 0x03, 0x04]), "A local file header comes first")
    }

    /// Revert-check: the CRC comparison in `DebugZipArchive.read` (a flipped data byte reads back).
    func testRead_corruptedEntry_isRefused() throws {
        var archive = try DebugZipArchive.make([DebugZipArchive.Entry(name: "a.txt", data: Data("hello".utf8))])
        let dataOffset = 30 + "a.txt".utf8.count
        archive[dataOffset] ^= 0xFF

        XCTAssertNil(DebugZipArchive.read(archive))
    }

    func testMake_pathTraversalName_isRefused() {
        XCTAssertThrowsError(try DebugZipArchive.make([DebugZipArchive.Entry(name: "../x", data: Data())]))
        XCTAssertThrowsError(try DebugZipArchive.make([DebugZipArchive.Entry(name: "/abs", data: Data())]))
    }

    func testDOSDateTime_before1980_isClampedToTheEpoch() {
        let (_, date) = DebugZipArchive.dosDateTime(Date(timeIntervalSince1970: 0))
        XCTAssertEqual(date >> 9, 0, "Year 1980 is DOS year 0")
    }
}
