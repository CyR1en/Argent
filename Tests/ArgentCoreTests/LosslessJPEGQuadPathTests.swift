import Foundation
import Testing
@testable import ArgentCore

@Suite struct LosslessJPEGQuadPathTests {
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

        let initial = 1 << (precision - 1)
        func difference(_ c: Int, _ x: Int, _ y: Int) -> Int {
            let at = { (xx: Int, yy: Int) in planes[c][yy * samples + xx] }
            let prediction = x > 0 ? at(x - 1, y) : (y > 0 ? at(x, y - 1) : initial)
            return at(x, y) - prediction
        }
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

        raw.tileOffsets = [0, 0]
        raw.tileByteCounts = [300, 32 * 8 + 65536 + 1]
        #expect(raw.quadSlotTileBytes(fileCount: 1 << 40) == 300)
        raw.tileByteCounts = [300, 32 * 8 + 65536]
        #expect(raw.quadSlotTileBytes(fileCount: 1 << 40) == 32 * 8 + 65536)
    }
}
