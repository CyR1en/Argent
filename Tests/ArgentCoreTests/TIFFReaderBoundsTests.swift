import Foundation
import Testing
@testable import ArgentCore

/// What the TIFF reader refuses, whichever way a value is asked for: an array whose first value lies in the file and
/// whose last does not, an IFD of no entries, and a read of no bytes, an array of no rationals among them, are a
/// truncated file, as they were when every value was read as its whole array.
@Suite struct TIFFReaderBoundsTests {
    private static func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    private static func u32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }

    /// 104 bytes: the header, IFD0 at 8 with six entries (to 86), an IFD of no entries at 86 (to 92), a rational,
    /// 3/2, at 92, and the first four bytes of another at 100, where the file ends.
    ///
    /// - 0x0100 SHORT, 4 values at 102: the first in the file, the other three past it.
    /// - 0x0101 LONG, 3 values at 100: likewise.
    /// - 0x0102 RATIONAL, 2 values at 92: the first, 3/2, in the file, the second ends past it.
    /// - 0x0103 RATIONAL, no values.
    /// - 0x0104 SHORT, 2 values inline, 7 and 9.
    /// - 0x0105 RATIONAL, 1 value at 92, 3/2.
    private static let file: Data = {
        var out = [0x49, 0x49] + u16(42) + u32(8)
        let entries: [(UInt16, UInt16, UInt32, [UInt8])] = [
            (0x0100, 3, 4, u32(102)), (0x0101, 4, 3, u32(100)), (0x0102, 5, 2, u32(92)),
            (0x0103, 5, 0, u32(92)), (0x0104, 3, 2, u16(7) + u16(9)), (0x0105, 5, 1, u32(92)),
        ]
        out += u16(UInt16(entries.count))
        for (tag, type, count, value) in entries { out += u16(tag) + u16(type) + u32(count) + value }
        out += u32(86)
        precondition(out.count == 86)
        out += u16(0) + u32(0)
        out += u32(3) + u32(2) + u32(5)
        precondition(out.count == 104)
        return Data(out)
    }()

    /// Whether `body` throws `ARWLayout.ReadError.truncated`.
    private func truncates(_ body: () throws -> Any?) -> Bool {
        do {
            _ = try body()
            return false
        } catch ARWLayout.ReadError.truncated {
            return true
        } catch {
            return false
        }
    }

    private func withReader(_ body: (TIFFReader) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-tiff-bounds-\(UUID().uuidString).tif")
        try Self.file.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try body(try TIFFReader(url: url))
    }

    /// Only a file URL is opened: another scheme's URL with a local file's path is not read as that file, as
    /// `FileHandle(forReadingFrom:)` read it. Every reader of a raw opens it through `TIFFReader(url:)`.
    @Test func refusesAURLOfAnotherScheme() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-tiff-bounds-\(UUID().uuidString).tif")
        try Self.file.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: Never.self) { _ = try TIFFReader(url: url) }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "example.invalid"
        components.path = url.path
        let remote = try #require(components.url)
        #expect(remote.path == url.path && !remote.isFileURL)
        #expect(throws: CocoaError.self) { _ = try TIFFReader(url: remote) }
        #expect(throws: CocoaError.self) { try ARWLayout.read(from: remote) }
        #expect(throws: CocoaError.self) { try ARWFrameInfo.read(from: remote) }
    }

    @Test func refusesAnArrayThatEndsPastTheFile() throws {
        try withReader { reader in
            let ifd = try reader.readIFD(at: 8)
            for tag: UInt16 in [0x0100, 0x0101, 0x0102] {
                let entry = try #require(ifd[tag])
                #expect(truncates { try reader.integers(entry) }, "tag \(tag)")
                #expect(truncates { try reader.firstInteger(entry) }, "tag \(tag)")
                #expect(truncates { try reader.doubles(entry) }, "tag \(tag)")
                #expect(truncates { try reader.firstDouble(entry) }, "tag \(tag)")
            }
            // What lies in the file still reads.
            #expect(try reader.firstInteger(#require(ifd[0x0104])) == 7)
            #expect(try reader.integers(#require(ifd[0x0104])) == [7, 9])
            #expect(try reader.firstDouble(#require(ifd[0x0105])) == 1.5)
            #expect(try reader.doubles(#require(ifd[0x0105])) == [1.5])
            #expect(try reader.firstInteger(#require(ifd[0x0105])) == 2)
        }
    }

    @Test func refusesAnArrayOfNoRationals() throws {
        try withReader { reader in
            let entry = try #require(try reader.readIFD(at: 8)[0x0103])
            #expect(truncates { try reader.doubles(entry) })
            #expect(truncates { try reader.firstDouble(entry) })
            // As integers, no values are none.
            #expect(try reader.integers(entry) == [])
            #expect(try reader.firstInteger(entry) == nil)
        }
    }

    @Test func refusesAnIFDOfNoEntriesAndAReadOfNoBytes() throws {
        try withReader { reader in
            #expect(truncates { try reader.readIFD(at: 86) })
            #expect(truncates { try reader.readIFDWithNext(at: 86) })
            let next = try reader.nextIFDOffset(after: 8)
            #expect(next == 86)
            #expect(truncates { try reader.bytes(at: 40, count: 0) })
            let bytes = try reader.bytes(at: 92, count: 2)
            #expect(bytes == [3, 0])
        }
    }
}
