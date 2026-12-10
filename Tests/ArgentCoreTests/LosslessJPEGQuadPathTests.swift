import Foundation
import Testing
@testable import ArgentCore

/// The decoder's shortcuts for four-component scans and the four-tile path of the lossless L
/// files: each gives what the general decoder gives, or leaves the scan or tile to it.
@Suite struct LosslessJPEGQuadPathTests {
    /// Four components a sample apart in a one-sample MCU overlap: each writes over the sample the
    /// next one predicts from. The decode reads every prediction back from the destination, as the
    /// general decoder does, rather than keeping each component's last sample.
    @Test func overlappingComponentsPredictFromWhatIsWritten() throws {
        let lines = 3, samples = 9, precision = 14
        let planes = (0..<4).map { c in
            (0..<(lines * samples)).map { i in (i * 37 + c * 1013 + (i * i) % 11) % (1 << precision) }
        }
        let stream = LosslessJPEGEncoder(precision: precision, predictor: 1).encode(planes, lines: lines, samplesPerLine: samples)
        let layout = LosslessJPEG.Layout(columnStep: 1, rowStep: 1, columnOffsets: [0, 1, 2, 3], rowOffsets: [0, 0, 0, 0])
        let extent = layout.extent(lines: lines, samplesPerLine: samples)
        var decoded = [UInt16](repeating: 0, count: extent.width * extent.height)
        try stream.withUnsafeBytes { bytes in
            let header = try LosslessJPEG.header(bytes)
            try decoded.withUnsafeMutableBufferPointer {
                try LosslessJPEG.decode(bytes, header: header, into: $0.baseAddress!, pitch: extent.width, layout: layout)
            }
        }

        // The encoder's differences, each plane predicted from itself (H.1.2.1, predictor 1) ...
        let initial = 1 << (precision - 1)
        func difference(_ c: Int, _ x: Int, _ y: Int) -> Int {
            let at = { (xx: Int, yy: Int) in planes[c][yy * samples + xx] }
            let prediction = x > 0 ? at(x - 1, y) : (y > 0 ? at(x, y - 1) : initial)
            return at(x, y) - prediction
        }
        // ... added to the predictions as read back from the destination, in scan order.
        var expected = [Int](repeating: 0, count: extent.width * extent.height)
        for y in 0..<lines {
            for x in 0..<samples {
                for c in 0..<4 {
                    let at = y * extent.width + x + c
                    let prediction = x > 0 ? expected[at - 1] : (y > 0 ? expected[at - extent.width] : initial)
                    expected[at] = (prediction + difference(c, x, y)) & 0xFFFF
                }
            }
        }
        #expect(decoded.map(Int.init) == expected)
    }

    /// The four-tile path decodes four tiles on the table every tile of the file shares, the one
    /// parsed from the first tile. A tile with other tables is left to the one-tile decoder without
    /// building them, and still lands where it belongs.
    @Test func leavesATileWithItsOwnTablesToTheOneTileDecoder() throws {
        var tiles = (0..<8).map { syntheticTile($0 % 4, $0 / 4) }
        var other = LosslessJPEGEncoder(precision: 14, predictor: 1)
        other.lengths = [3, 3, 3, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 10]
        let planes = (0..<4).map { c in
            (0..<(2 * 4)).map { i in syntheticSample(8 + (i % 4) * 2 + (c & 1), (i / 4) * 2 + (c >> 1)) }
        }
        tiles[1] = other.encode(planes, lines: 2, samplesPerLine: 4)

        try tiles[0].withUnsafeBytes { first in
            let cache = try #require(LosslessJPEG.parseDHTCache(first))
            #expect(LosslessJPEG.parseFastBayerQuadTile(first, cachedDHT: cache, tileWidth: 8, tileHeight: 4) != nil)
            try tiles[1].withUnsafeBytes { second in
                _ = try LosslessJPEG.header(second)
                #expect(LosslessJPEG.parseFastBayerQuadTile(second, cachedDHT: cache, tileWidth: 8, tileHeight: 4) == nil)
            }
        }

        let data = syntheticLosslessFile(across: 4, down: 2, tiles: tiles)
        let url = try temporaryRaw(data)
        defer { try? FileManager.default.removeItem(at: url) }
        let raw = try SonyLosslessRaw.read(from: url)
        var mosaic = [UInt16](repeating: 0, count: raw.width * raw.height)
        try data.withUnsafeBytes { bytes in
            try mosaic.withUnsafeMutableBufferPointer { try raw.decodeTiles(bytes, into: $0.baseAddress!) }
        }
        for y in 0..<raw.height {
            for x in 0..<raw.width { #expect(Int(mosaic[y * raw.width + x]) == syntheticSample(x, y), "at \(x), \(y)") }
        }
    }

    /// A tile's byte count is the file's word. The four-tile path sizes its scratch by the largest
    /// tile that lies inside the file and could be that long, so a count of gigabytes costs no
    /// scratch, and the tile it names is refused as it always was.
    @Test func sizesTheScratchByTilesThatCanBeRead() throws {
        let tiles = (0..<8).map { syntheticTile($0 % 4, $0 / 4) }
        let data = syntheticLosslessFile(across: 4, down: 2, tiles: tiles)
        let url = try temporaryRaw(data)
        defer { try? FileManager.default.removeItem(at: url) }
        var raw = try SonyLosslessRaw.read(from: url)
        let largest = tiles.map(\.count).max()!
        #expect(raw.quadSlotTileBytes(fileCount: data.count) == largest)

        raw.tileByteCounts[5] = Int(UInt32.max)
        #expect(raw.quadSlotTileBytes(fileCount: data.count) == tiles.enumerated().filter { $0.offset != 5 }.map(\.element.count).max()!)
        var mosaic = [UInt16](repeating: 0, count: raw.width * raw.height)
        do {
            try data.withUnsafeBytes { bytes in
                try mosaic.withUnsafeMutableBufferPointer { try raw.decodeTiles(bytes, into: $0.baseAddress!) }
            }
            Issue.record("a tile past the end of the file decoded")
        } catch let error as SonyLosslessRaw.TileError {
            #expect(error.tile == 5)
            #expect(error.underlying as? LosslessJPEG.DecodeError == .truncated)
        }

        // Inside a file of any size, a count longer than an 8 by 4 tile's stream can be is not
        // taken either: 32 samples of at most 8 bytes each, and 64 KB of header segments.
        raw.tileOffsets = [0, 0]
        raw.tileByteCounts = [300, 32 * 8 + 65536 + 1]
        #expect(raw.quadSlotTileBytes(fileCount: 1 << 40) == 300)
        raw.tileByteCounts = [300, 32 * 8 + 65536]
        #expect(raw.quadSlotTileBytes(fileCount: 1 << 40) == 32 * 8 + 65536)
    }
}
