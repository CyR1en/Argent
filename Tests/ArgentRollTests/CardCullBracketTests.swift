import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

/// A card's cull reads each raw's header once and hands it to the bracket finder, so a bracket on the card is kept whole.
@Suite struct CardCullBracketTests {
    @Test func aBracketOnTheCardIsKeptWhole() async throws {
        let card = try Self.card([
            ("DSC00001.ARW", "2026:11:11 10:00:00", "100", (1, 250)),
            ("DSC00002.ARW", "2026:11:11 10:00:00", "250", (1, 500)),
            ("DSC00003.ARW", "2026:11:11 10:00:00", "400", (1, 125)),
            ("DSC00004.ARW", "2026:11:11 10:00:30", "000", (1, 250)),
        ])
        defer { try? FileManager.default.removeItem(at: card) }

        let cull = try await CardCull.run(folder: card)
        let shutters: [Double?] = [1.0 / 250, 1.0 / 500, 1.0 / 125, 1.0 / 250]
        #expect(cull.frames.map { $0.info?.exposureTime } == shutters)
        let headers = cull.frames.compactMap(\.info)
        #expect(headers.count == 4)
        #expect(headers.allSatisfy { $0.iso == 100 })
        #expect(headers.allSatisfy { $0.fNumber == 8 })
        #expect(headers.allSatisfy { $0.lensMetadata.focalLength == 35 })
        let bracket = try #require(cull.verdicts.first?.bracket)
        #expect(bracket.paths == (1...3).map { String(format: "DCIM/100MSDCF/DSC%05d.ARW", $0) })
        #expect(bracket.base == 0)
        let counts: [Int?] = [3, 3, 3, nil]
        #expect(cull.verdicts.map { $0.bracket?.count } == counts)
        #expect(cull.verdicts.allSatisfy { $0.keep })

        let off = try await CardCull.run(folder: card, settings: CullSettings(keepsBracketsWhole: false))
        #expect(off.verdicts.allSatisfy { $0.bracket == nil })
    }

    /// A card holding header-only ARWs in DCIM/100MSDCF: an a7 IV at f/8, ISO 100 and 35 mm, each frame with its own
    /// capture time and shutter.
    static func card(_ frames: [(name: String, captured: String, subseconds: String, shutter: (Int, Int))]) throws -> URL {
        let card = try temporaryFolder()
        let dcim = card.appendingPathComponent("DCIM/100MSDCF")
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        for frame in frames {
            try Data(exposureARW(captured: frame.captured, subseconds: frame.subseconds, shutter: frame.shutter))
                .write(to: dcim.appendingPathComponent(frame.name))
        }
        return card
    }

    /// A little-endian TIFF with IFD0's Model and Exif pointer, and an Exif IFD with the capture time, shutter,
    /// aperture, ISO and focal length: what `ARWFrameInfo` reads for a bracket, and no picture.
    static func exposureARW(captured: String, subseconds: String, shutter: (Int, Int), aperture: (Int, Int) = (8, 1),
                            iso: Int = 100, focal: (Int, Int) = (35, 1), model: String = "ILCE-7M4") -> [UInt8] {
        typealias Entry = (tag: Int, type: Int, count: Int, value: [UInt8])
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
        func ascii(_ text: String) -> Entry { (0, 2, text.utf8.count + 1, Array(text.utf8) + [0]) }
        func rational(_ tag: Int, _ value: (Int, Int)) -> Entry { (tag, 5, 1, u32(value.0) + u32(value.1)) }
        func tagged(_ tag: Int, _ entry: Entry) -> Entry { (tag, entry.type, entry.count, entry.value) }

        let exif: [Entry] = [
            rational(0x829A, shutter), rational(0x829D, aperture), (0x8827, 3, 1, u16(iso)),
            tagged(0x9003, ascii(captured)), tagged(0x9291, ascii(subseconds)), rational(0x920A, focal),
        ]
        let ifd0Offset = 8, ifd0Size = 2 + 2 * 12 + 4
        let exifOffset = ifd0Offset + ifd0Size, exifSize = 2 + exif.count * 12 + 4
        let ifd0: [Entry] = [tagged(0x0110, ascii(model)), (0x8769, 4, 1, u32(exifOffset))]

        var data: [UInt8] = []
        let dataStart = exifOffset + exifSize
        func directory(_ entries: [Entry]) -> [UInt8] {
            var bytes = u16(entries.count)
            for entry in entries {
                bytes += u16(entry.tag) + u16(entry.type) + u32(entry.count)
                if entry.value.count <= 4 {
                    bytes += entry.value + [UInt8](repeating: 0, count: 4 - entry.value.count)
                } else {
                    bytes += u32(dataStart + data.count)
                    data += entry.value + (entry.value.count % 2 == 1 ? [0] : [])
                }
            }
            return bytes + u32(0)
        }
        let header: [UInt8] = [0x49, 0x49] + u16(42) + u32(ifd0Offset)
        let first = directory(ifd0), second = directory(exif)
        return header + first + second + data
    }
}
