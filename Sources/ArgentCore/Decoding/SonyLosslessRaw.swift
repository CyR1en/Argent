import Foundation
import Synchronization

/// The full-resolution raw IFD of a Sony lossless-compressed L file, in the detail the in-house
/// decoder needs: the tile grid, the CFA, the black and white levels, the crop and the valid area.
///
/// Read with the same TIFF walk as `ARWLayout`. Everything the decode relies on is checked here,
/// so a file this accepts can be decoded without further guards, and a file it refuses goes to
/// Apple's decoder.
public struct SonyLosslessRaw: Sendable, Equatable {
    /// The longest stored side accepted: a Metal texture's longest side on Apple GPUs. The a7 IV
    /// stores about 7,000 by 4,700.
    public static let largestSide = 16384

    /// Stored size: whole tiles, padded beyond the valid area.
    public var width: Int
    public var height: Int
    public var tileWidth: Int
    public var tileHeight: Int
    public var tileOffsets: [Int]
    public var tileByteCounts: [Int]
    /// The colour of each position of the 2 by 2 CFA repeat, `(y & 1) * 2 + (x & 1)` in stored
    /// coordinates: 0 red, 1 green, 2 blue (TIFF/EP CFAPattern).
    public var cfa: [Int]
    /// Sony tag 0x7310, one level per CFA position in the same order.
    public var blackLevels: [Int]
    /// DNG WhiteLevel, 0xC61D, which Sony writes into the raw IFD: the value a saturated sample
    /// holds (16383 on the a7 IV, measured: the sample's clipped highlights read exactly that).
    public var whiteLevel: Int
    public var cropOrigin: ARWLayout.Point
    public var cropSize: ARWLayout.Size
    /// Sony tag 0x7038: how much of the stored area is image.
    public var validSize: ARWLayout.Size
    /// The lens corrections the camera wrote, tags 0x7031 to 0x7037; `nil` without them.
    public var lens: SonyLensCorrection? = nil

    /// The mosaic the tiles decode to, as the demosaic reads it.
    public var mosaicLayout: BayerMosaicLayout {
        BayerMosaicLayout(pitch: width, cropOrigin: cropOrigin, cropSize: cropSize, validSize: validSize,
                          cfa: cfa, blackLevels: blackLevels, whiteLevel: whiteLevel)
    }

    public var tilesAcross: Int { (width + tileWidth - 1) / tileWidth }

    public enum ReadError: Error, CustomStringConvertible, Equatable {
        case notLosslessBayer
        case unsupported(String)

        public var description: String {
            switch self {
            case .notLosslessBayer: return "not a lossless-compressed Bayer (L) raw"
            case .unsupported(let what): return "unsupported lossless L layout: \(what)"
            }
        }
    }

    public static func read(from url: URL) throws -> SonyLosslessRaw {
        let reader = try TIFFReader(url: url)
        return try parse(reader)
    }

    static func parse(_ reader: TIFFReader) throws -> SonyLosslessRaw {
        let ifd0 = try reader.readIFD(at: reader.firstIFDOffset)
        let subIFDs = try ifd0[0x014A].map { try reader.integers($0) } ?? []
        for offset in subIFDs {
            let ifd = try reader.readIFD(at: offset)
            let subfileType = try ifd[0x00FE].flatMap { try reader.firstInteger($0) } ?? 0
            guard subfileType == 0, ifd[0x0103] != nil else { continue }
            return try parseRawIFD(ifd, reader: reader)
        }
        throw ARWLayout.ReadError.noRawIFD
    }

    static func parseRawIFD(_ ifd: [UInt16: TIFFReader.Entry], reader: TIFFReader) throws -> SonyLosslessRaw {
        guard let compressionEntry = ifd[0x0103] else { throw ARWLayout.ReadError.noRawIFD }
        func values(_ tag: UInt16) throws -> [Int] { try ifd[tag].map { try reader.integers($0) } ?? [] }
        func value(_ tag: UInt16) throws -> Int? { try ifd[tag].flatMap { try reader.firstInteger($0) } }

        let compression = try reader.firstInteger(compressionEntry) ?? 0
        let photometric = try value(0x0106) ?? 0
        guard compression == 7, photometric == 32803 else { throw ReadError.notLosslessBayer }

        let width = try value(0x0100) ?? 0, height = try value(0x0101) ?? 0
        let tileWidth = try value(0x0142) ?? 0, tileHeight = try value(0x0143) ?? 0
        let offsets = try values(0x0144), counts = try values(0x0145)
        let samples = try value(0x0115) ?? 1
        let bits = try value(0x0102) ?? 0
        guard samples == 1 else { throw ReadError.unsupported("\(samples) samples a pixel") }
        guard (8...16).contains(bits) else { throw ReadError.unsupported("\(bits) bits a sample") }
        guard width > 0, height > 0, tileWidth > 0, tileHeight > 0,
              tileWidth % 2 == 0, tileHeight % 2 == 0, width % tileWidth == 0, height % tileHeight == 0
        else { throw ReadError.unsupported("a \(width) by \(height) frame in \(tileWidth) by \(tileHeight) tiles") }
        // No larger than a Metal texture's side, which the frame is demosaicked into; the
        // mosaic's length is then far from overflowing.
        guard width <= Self.largestSide, height <= Self.largestSide else {
            throw ReadError.unsupported("a stored frame of \(width) by \(height)")
        }
        let tiles = (width / tileWidth) * (height / tileHeight)
        guard offsets.count == tiles, counts.count == tiles else {
            throw ReadError.unsupported("\(offsets.count) tile offsets for \(tiles) tiles")
        }

        let repeatDim = try values(0x828D)
        let pattern = try values(0x828E)
        guard repeatDim == [2, 2], pattern.count == 4, Set(pattern) == [0, 1, 2],
              pattern.filter({ $0 == 1 }).count == 2, pattern[0] != 1 ? pattern[3] != 1 : pattern[3] == 1
        else { throw ReadError.unsupported("CFA \(repeatDim) \(pattern)") }

        let black = try values(0x7310)
        guard black.count == 4 else { throw ReadError.unsupported("\(black.count) black levels") }
        guard let white = try value(0xC61D), black.allSatisfy({ $0 >= 0 && $0 < white }), white < 1 << bits else {
            throw ReadError.unsupported("black \(black) and white \(try value(0xC61D) ?? -1)")
        }

        let origin = try values(0xC61F), size = try values(0xC620), valid = try values(0x7038)
        guard origin.count == 2, size.count == 2, valid.count == 2 else { throw ReadError.unsupported("no crop or valid area") }
        let raw = SonyLosslessRaw(
            width: width, height: height, tileWidth: tileWidth, tileHeight: tileHeight,
            tileOffsets: offsets, tileByteCounts: counts, cfa: pattern, blackLevels: black, whiteLevel: white,
            cropOrigin: ARWLayout.Point(x: origin[0], y: origin[1]),
            cropSize: ARWLayout.Size(width: size[0], height: size[1]),
            validSize: ARWLayout.Size(width: valid[0], height: valid[1]),
            lens: SonyLensCorrection.parse(ifd, reader: reader))
        // The demosaic reads three samples beyond the crop on every side.
        guard raw.validSize.width <= width, raw.validSize.height <= height, raw.cropSize.width > 0, raw.cropSize.height > 0,
              raw.cropOrigin.x >= 0, raw.cropOrigin.y >= 0,
              raw.cropOrigin.x + raw.cropSize.width <= raw.validSize.width,
              raw.cropOrigin.y + raw.cropSize.height <= raw.validSize.height
        else { throw ReadError.unsupported("crop \(origin) \(size) outside the valid \(valid)") }
        return raw
    }

    /// Decodes every tile of `file`, the whole ARW in memory, into `destination`, a buffer of
    /// `width` by `height` samples, the tiles in parallel. Each tile is an independent lossless
    /// JPEG whose four components are the corners of the Bayer quads it covers.
    public func decodeTiles(_ file: UnsafeRawBufferPointer, into destination: UnsafeMutablePointer<UInt16>) throws {
        let totalTiles = tileOffsets.count
        guard totalTiles > 0 else { return }
        // Parse tile 0's DHT once so every tile with identical DHT bytes shares the compact table.
        var cachedDHT: LosslessJPEG.DHTCache?
        let firstOffset = tileOffsets[0], firstCount = tileByteCounts[0]
        if firstOffset >= 0, firstCount > 0, firstOffset <= file.count - firstCount {
            cachedDHT = LosslessJPEG.parseDHTCache(UnsafeRawBufferPointer(rebasing: file[firstOffset..<(firstOffset + firstCount)]))
        }
        let failure = TileFailure()
        let target = TileTarget(file: file, destination: destination, cachedDHT: cachedDHT)
        let across = tilesAcross
        let quads = totalTiles / 4
        let aligned32 = (UInt(bitPattern: destination) & 3) == 0 && (width & 1) == 0 && (tileWidth & 1) == 0

        if quads > 0 && aligned32 && (tileWidth / 2) <= 1024 {
            let maxTileBytes = quadSlotTileBytes(fileCount: file.count)
            let slotBytes = maxTileBytes + (tileWidth / 2) * 16 + 64
            let workers = min(quads, max(1, ProcessInfo.processInfo.activeProcessorCount))
            let nextQuad = Atomic<Int>(0)
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: slotBytes * 4)
                defer { scratch.deallocate() }
                let sc0 = scratch
                let sc1 = scratch + slotBytes
                let sc2 = scratch + slotBytes * 2
                let sc3 = scratch + slotBytes * 3
                while true {
                    let q = nextQuad.wrappingAdd(1, ordering: .relaxed).oldValue
                    if q >= quads { break }
                    let i0 = q * 4, i1 = i0 + 1, i2 = i0 + 2, i3 = i0 + 3
                    if !decodeQuadFast(i0, i1, i2, i3, target.file, cachedDHT: target.cachedDHT,
                                       across: across, slotTileBytes: maxTileBytes, into: target.destination,
                                       sc0: sc0, sc1: sc1, sc2: sc2, sc3: sc3) {
                        for idx in i0...i3 {
                            do {
                                try decodeTile(idx, target.file, cachedDHT: target.cachedDHT, across: across, into: target.destination)
                            } catch {
                                failure.record(idx, error)
                            }
                        }
                    }
                }
            }
            for idx in (quads * 4)..<totalTiles {
                do {
                    try decodeTile(idx, target.file, cachedDHT: target.cachedDHT, across: across, into: target.destination)
                } catch {
                    failure.record(idx, error)
                }
            }
        } else {
            DispatchQueue.concurrentPerform(iterations: totalTiles) { index in
                do {
                    try decodeTile(index, target.file, cachedDHT: target.cachedDHT, across: across, into: target.destination)
                } catch {
                    failure.record(index, error)
                }
            }
        }
        if let (index, error) = failure.first { throw TileError(tile: index, underlying: error) }
    }

    /// The most bytes of one tile the four-tile path unstuffs into a worker's scratch: the largest
    /// count of a tile that lies inside the file's `fileCount` bytes and is no longer than a tile of
    /// its size can be (a sample's code and extra bits take at most 31 bits, 4 bytes, and stuffing at
    /// most doubles them; 64 KB more for its header segments). The counts are the file's word: a tile
    /// beyond either bound goes to `decodeTile`, which refuses it or decodes the same samples, and the
    /// scratch, four slots a worker, is bounded by the tile's size and the workers whatever the file claims
    /// (for a small tile the 64 KB of headers is most of a slot).
    func quadSlotTileBytes(fileCount: Int) -> Int {
        let limit = tileWidth * tileHeight * 8 + 65536
        var largest = 0
        for (offset, count) in zip(tileOffsets, tileByteCounts)
        where offset >= 0 && count > 0 && count <= limit && offset <= fileCount - count && count > largest {
            largest = count
        }
        return largest
    }

    private func decodeQuadFast(_ i0: Int, _ i1: Int, _ i2: Int, _ i3: Int,
                                _ file: UnsafeRawBufferPointer, cachedDHT: LosslessJPEG.DHTCache?,
                                across: Int, slotTileBytes: Int, into destination: UnsafeMutablePointer<UInt16>,
                                sc0: UnsafeMutablePointer<UInt8>, sc1: UnsafeMutablePointer<UInt8>,
                                sc2: UnsafeMutablePointer<UInt8>, sc3: UnsafeMutablePointer<UInt8>) -> Bool {
        let o0 = tileOffsets[i0], c0 = tileByteCounts[i0]
        let o1 = tileOffsets[i1], c1 = tileByteCounts[i1]
        let o2 = tileOffsets[i2], c2 = tileByteCounts[i2]
        let o3 = tileOffsets[i3], c3 = tileByteCounts[i3]
        guard c0 <= slotTileBytes, c1 <= slotTileBytes, c2 <= slotTileBytes, c3 <= slotTileBytes,
              o0 >= 0, c0 > 0, o0 <= file.count - c0,
              o1 >= 0, c1 > 0, o1 <= file.count - c1,
              o2 >= 0, c2 > 0, o2 <= file.count - c2,
              o3 >= 0, c3 > 0, o3 <= file.count - c3,
              let fileBase = file.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
        let b0 = UnsafeRawBufferPointer(rebasing: file[o0..<(o0 + c0)])
        let b1 = UnsafeRawBufferPointer(rebasing: file[o1..<(o1 + c1)])
        let b2 = UnsafeRawBufferPointer(rebasing: file[o2..<(o2 + c2)])
        let b3 = UnsafeRawBufferPointer(rebasing: file[o3..<(o3 + c3)])
        guard let h0 = LosslessJPEG.parseFastBayerQuadTile(b0, cachedDHT: cachedDHT, tileWidth: tileWidth, tileHeight: tileHeight),
              let h1 = LosslessJPEG.parseFastBayerQuadTile(b1, cachedDHT: cachedDHT, tileWidth: tileWidth, tileHeight: tileHeight),
              let h2 = LosslessJPEG.parseFastBayerQuadTile(b2, cachedDHT: cachedDHT, tileWidth: tileWidth, tileHeight: tileHeight),
              let h3 = LosslessJPEG.parseFastBayerQuadTile(b3, cachedDHT: cachedDHT, tileWidth: tileWidth, tileHeight: tileHeight),
              h0.table === h1.table, h0.table === h2.table, h0.table === h3.table,
              h0.precision == h1.precision, h0.precision == h2.precision, h0.precision == h3.precision else { return false }
        let d0 = destination + ((i0 / across) * tileHeight) * width + (i0 % across) * tileWidth
        let d1 = destination + ((i1 / across) * tileHeight) * width + (i1 % across) * tileWidth
        let d2 = destination + ((i2 / across) * tileHeight) * width + (i2 % across) * tileWidth
        let d3 = destination + ((i3 / across) * tileHeight) * width + (i3 % across) * tileWidth
        return LosslessJPEG.decodeBayerQuadP1Quad(
            src0: fileBase + o0 + h0.scanOffset, len0: h0.end - h0.scanOffset, dst0: d0,
            src1: fileBase + o1 + h1.scanOffset, len1: h1.end - h1.scanOffset, dst1: d1,
            src2: fileBase + o2 + h2.scanOffset, len2: h2.end - h2.scanOffset, dst2: d2,
            src3: fileBase + o3 + h3.scanOffset, len3: h3.end - h3.scanOffset, dst3: d3,
            sc0: sc0, sc1: sc1, sc2: sc2, sc3: sc3,
            precision: h0.precision, lines: h0.lines, samplesPerLine: h0.samplesPerLine,
            table: h0.table, pitch: width)
    }

    /// A failure in one tile.
    public struct TileError: Error, CustomStringConvertible {
        public var tile: Int
        public var underlying: Error
        public var description: String { "tile \(tile): \(underlying)" }
    }

    func decodeTile(_ index: Int, _ file: UnsafeRawBufferPointer, cachedDHT: LosslessJPEG.DHTCache? = nil,
                    across: Int? = nil, into destination: UnsafeMutablePointer<UInt16>) throws {
        let offset = tileOffsets[index], count = tileByteCounts[index]
        guard offset >= 0, count > 0, offset <= file.count - count else { throw LosslessJPEG.DecodeError.truncated }
        let bytes = UnsafeRawBufferPointer(rebasing: file[offset..<(offset + count)])
        let stride = across ?? tilesAcross
        let x = (index % stride) * tileWidth, y = (index / stride) * tileHeight
        do {
            try LosslessJPEG.decodeBayerQuadTile(bytes, cachedDHT: cachedDHT, into: destination + y * width + x,
                                                 pitch: width, tileWidth: tileWidth, tileHeight: tileHeight)
        } catch {
            // A tile it refuses goes through the general decoder, header, tile size and scan, which meets a tile's
            // faults in the order they were always met: the error is that one, whichever of several a tile has.
            let header = try LosslessJPEG.header(bytes)
            let extent = LosslessJPEG.Layout.bayerQuad.extent(lines: header.lines, samplesPerLine: header.samplesPerLine)
            guard header.components.count == 4, extent.width == tileWidth, extent.height == tileHeight else {
                throw LosslessJPEG.DecodeError.unsupported(
                    "a tile of \(header.components.count) components, \(header.samplesPerLine) by \(header.lines), in \(tileWidth) by \(tileHeight)")
            }
            try LosslessJPEG.decode(bytes, header: header, into: destination + y * width + x, pitch: width, layout: .bayerQuad)
        }
    }
}

/// The file and the mosaic, for the tile workers: the file is only read, and each worker writes
/// only its own tile's samples.
private struct TileTarget: @unchecked Sendable {
    let file: UnsafeRawBufferPointer
    let destination: UnsafeMutablePointer<UInt16>
    let cachedDHT: LosslessJPEG.DHTCache?
}

/// The first tile to fail, from whichever thread found it.
private final class TileFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: (Int, Error)?

    func record(_ index: Int, _ error: Error) {
        lock.withLock {
            if failure == nil || index < failure!.0 { failure = (index, error) }
        }
    }

    var first: (Int, Error)? { lock.withLock { failure } }
}

/// A Bayer mosaic of 16-bit samples in memory, as the demosaic reads it.
public struct BayerMosaicLayout: Sendable, Equatable {
    /// Samples a row.
    public var pitch: Int
    public var cropOrigin: ARWLayout.Point
    public var cropSize: ARWLayout.Size
    /// The area of real samples from the origin; the demosaic reflects reads beyond it.
    public var validSize: ARWLayout.Size
    /// Colour by CFA position `(y & 1) * 2 + (x & 1)`: 0 red, 1 green, 2 blue.
    public var cfa: [Int]
    /// Per CFA position.
    public var blackLevels: [Int]
    public var whiteLevel: Int

    public init(pitch: Int, cropOrigin: ARWLayout.Point, cropSize: ARWLayout.Size, validSize: ARWLayout.Size,
                cfa: [Int], blackLevels: [Int], whiteLevel: Int) {
        self.pitch = pitch
        self.cropOrigin = cropOrigin
        self.cropSize = cropSize
        self.validSize = validSize
        self.cfa = cfa
        self.blackLevels = blackLevels
        self.whiteLevel = whiteLevel
    }
}
